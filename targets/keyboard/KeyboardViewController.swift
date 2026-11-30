// Quotekey keyboard panel (Plan A-lite): Check · Counter · Explain, above the keys.
//
// Built by the iOS workflow (.github/workflows). It follows the design rules in implementation.md:
//   - a panel, not a typing keyboard; the globe key returns to the normal keyboard
//   - one model call per tap, not streamed; rule-based replies if the model is unavailable
//   - it does no setup of its own: it reads the pack the main app prepared
//   - it re-implements only the leak-guard number checks and the reply templates
//
// "A-lite" means the keyboard calls Apple's on-device model directly (FoundationModels) and
// never the network, so it makes no Firebase call. The main app keeps every Firebase AI Logic
// call. If test T3 passed, swap `OnDevice.respond` for a Firebase AI Logic hybrid session.

import UIKit
import Security
#if canImport(FoundationModels)
import FoundationModels
#endif

// MARK: - Pack (written by the app: src/engine/pack.ts)

struct PackLimits: Codable { let maxRate: Double; let maxFees: Double; let targetRate: Double }
struct PackReveal: Codable { let competingQuote: Bool; let creditBand: Bool; let deadline: Bool }
struct PackQuote: Codable { let rate: Double; let written: Bool }
struct PackRange: Codable { let low: Double; let high: Double }
struct PackDeal: Codable {
  let id: String; let label: String; let lender: String; let contact: String?
  let loanType: String; let amount: Double; let termMonths: Double
  let limits: PackLimits?; let reveal: PackReveal; let quote: PackQuote?; let range: PackRange?
}
struct Pack: Codable { let v: Int; let at: String?; let activeId: String?; let deals: [PackDeal] }

enum PackStore {
  static let account = "secondlook.pack.v1"
  static let defaultsKey = "secondlook.pack.imported"

  /// The pack shared through the keychain (see SharedKeychain.swift) or imported from the clipboard
  /// code. A pack whose deal has limits wins over one without, so a stale copy never hides the
  /// limits the user just locked.
  /// The status of the last keychain read: 0 found, -25300 nothing saved, -34018 not shared in this build.
  static var keychainStatus: OSStatus = 0

  static func load() -> Pack? {
    var shared: Pack?
    let read = SLSharedKeychain.read(account)
    keychainStatus = read.status
    if let json = read.value, let data = json.data(using: .utf8),
       let p = try? JSONDecoder().decode(Pack.self, from: data), !p.deals.isEmpty {
      shared = p
    }
    // The app also puts the pack on a named pasteboard that only apps from the same signing team
    // can read. It works on sideloaded builds, where the shared keychain group is stripped. iOS
    // drops it when the app quits, so the keyboard keeps a copy.
    var fromApp: Pack?
    if let pb = UIPasteboard(name: UIPasteboard.Name(account), create: false), let json = pb.string,
       let data = json.data(using: .utf8), let p = try? JSONDecoder().decode(Pack.self, from: data) {
      fromApp = p
      UserDefaults.standard.set(data, forKey: defaultsKey)
    }
    pasteboardFound = fromApp != nil
    var imported: Pack?
    if let data = UserDefaults.standard.data(forKey: defaultsKey) { imported = try? JSONDecoder().decode(Pack.self, from: data) }
    // Newest pack that has limits; then the newest of any.
    let all = [fromApp, shared, imported].compactMap { $0 }
    let newest: ([Pack]) -> Pack? = { list in list.max { ($0.at ?? "") < ($1.at ?? "") } }
    return newest(all.filter { hasLimits($0) }) ?? newest(all)
  }

  /// Whether the last load found the pack on the app's named pasteboard.
  static var pasteboardFound = false

  static func hasLimits(_ p: Pack) -> Bool {
    let d = p.deals.first { $0.id == p.activeId } ?? p.deals.first
    return d?.limits != nil
  }

  /// "SL1.<checksum>.<base64url JSON>" copied from the app's Keyboard tab.
  static func importCode(_ code: String) -> Bool {
    let parts = code.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: ".")
    guard parts.count == 3, parts[0] == "SL1" else { return false }
    var b64 = String(parts[2]).replacingOccurrences(of: "-", with: "+").replacingOccurrences(of: "_", with: "/")
    while b64.count % 4 != 0 { b64 += "=" }
    guard let data = Data(base64Encoded: b64), (try? JSONDecoder().decode(Pack.self, from: data)) != nil else { return false }
    UserDefaults.standard.set(data, forKey: defaultsKey)
    return true
  }
}

// MARK: - Rules (a small port of src/engine)

enum Rules {
  static func firstMatch(_ pattern: String, in text: String) -> Double? {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]),
          let m = re.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
          let r = Range(m.range(at: 1), in: text) else { return nil }
    return Double(text[r].replacingOccurrences(of: ",", with: ""))
  }
  static func has(_ pattern: String, _ s: String) -> Bool {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return false }
    return re.firstMatch(in: s, range: NSRange(s.startIndex..., in: s)) != nil
  }
  // Emails mention other percentages before the offer ("your current rate is 7.125%",
  // "20% down", "75% LTV"). Same skips as src/engine/extract.ts.
  static let rateSkipBefore = #"\b(current(ly)?|existing|old|previous|prior|average|paying( about)?)( (interest )?rate| loan| mortgage| apr)?( is| was| of| at| sits at|:)?( (about|around|roughly))?\s*$|(down payment|ltv|loan[- ]to[- ]value)( of| is| at|:)?\s*$"#
  static let rateSkipAfter = #"^\s*(down|ltv|loan[- ]to[- ]value|of (the )?(home|purchase|price|value)|equity|cash back|off)\b"#
  /// The offered note rate; the APR only if no note rate is given.
  static func rate(_ text: String) -> Double? {
    guard let re = try? NSRegularExpression(pattern: #"(\d{1,2}(?:\.\d{1,3})?)\s?%"#) else { return nil }
    let ns = text as NSString
    var apr: Double? = nil
    for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      guard let v = Double(ns.substring(with: m.range(at: 1))), v > 0, v < 40 else { continue }
      let start = m.range.location
      let end = m.range.location + m.range.length
      let lineStart = max(0, start - 40)
      var line = ns.substring(with: NSRange(location: lineStart, length: start - lineStart))
      if let nl = line.range(of: "\n", options: .backwards) { line = String(line[nl.upperBound...]) }
      let after = ns.substring(with: NSRange(location: end, length: min(24, ns.length - end)))
      if has(rateSkipBefore, line) || has(rateSkipAfter, after) { continue }
      let b0 = max(0, start - 12)
      let before = ns.substring(with: NSRange(location: b0, length: start - b0))
      if has(#"^\s*(apr|a\.p\.r\.)"#, after) || has(#"apr( of| is| at)?\s*$"#, before) {
        if apr == nil { apr = v }
        continue
      }
      return v
    }
    return apr
  }
  static func fees(_ text: String) -> Double? {
    firstMatch(#"\$\s?(\d{1,3}(?:,\d{3})+|\d+)(?:\.\d{1,2})?\s?(?:in )?(?:total )?(?:lender |closing )?(?:fees?|closing costs?)"#, in: text)
      ?? firstMatch(#"(?:lender |closing |origination )?(?:fees?|closing costs?)\s*(?:of|are|is|total|:)?\s*\$\s?(\d{1,3}(?:,\d{3})+|\d+)"#, in: text)
  }
  static func percents(_ text: String) -> [Double] {
    guard let re = try? NSRegularExpression(pattern: #"(\d{1,2}(?:\.\d{1,3})?)\s?%"#) else { return [] }
    return re.matches(in: text, range: NSRange(text.startIndex..., in: text)).compactMap { m in
      Range(m.range(at: 1), in: text).flatMap { Double(text[$0]) }
    }
  }

  // Scam rules: the same rules and weights as src/engine/scamRules.ts.
  // Appraisal and credit-report fees are often paid up front to real lenders, so they don't count.
  static let upfrontFee: String = [
    #"(pay|send|wire|deposit|remit|purchase|buy|need|requires?|required)\b.{0,50}\b(?<!appraisal |credit report )(fee|deposit|insurance|bond|tax|charge)s?\b.{0,70}\b(release|unlock|receive|claim|activate|proceed|process|fund|funding|hold|before|to get|first)"#,
    #"\b(processing|advance|insurance|release|activation|verification|transfer|reservation|enrollment)\s+fee\b.{0,50}\b(today|now|first|before|release|upfront|up front)"#,
    #"\b(fee|deposit)s?\b.{0,20}\b(is |are )?(due|required|needed)\b.{0,30}\b(before|to (release|unlock|fund|lock|receive))"#,
    #"\b(pay|send|wire|deposit)\s+(a |the |an )?\$\s?\d[\d,]*.{0,40}\bto (activate|release|unlock|receive|get|claim)\b"#,
    #"upfront (fee|payment)|up-front (fee|payment)|payments? in advance"#,
  ].joined(separator: "|")
  static let scamSigns: [(String, String, Int)] = [
    (upfrontFee, "Asks for a fee before any money is paid out", 4),
    (#"\b(pay|send|act|respond|claim|confirm|click)\b.{0,40}\b(today|now|immediately|right away|within \d+ ?(hours?|hrs?|minutes?|mins?))|expires in \d+ ?(min|hour)|before it expires|expires (soon|today|tonight)|(today|tonight|this week) only|limited (time|spots)|last chance|final notice|act fast|urgent"#,
     "Pressure to pay today", 2),
    (#"https?://|www\.|\b[a-z0-9-]+\.(com|net|org|io|co|info|biz|us|loans?|finance|xyz|top|site|online|click|link|example|app)\b"#, "Link goes to a site that isn't a known lender", 2),
    (#"guaranteed approval|no credit check|100% approv|approval guaranteed|bad credit ok|everyone (is )?approved"#, "Promises approval with no credit check", 3),
    (#"gift ?cards?|bitcoin|\bcrypto|\busdt\b|western union|moneygram|\bzelle\b|cash ?app|wire transfer|\b(by|via) wire\b|prepaid (debit )?card"#, "Wants payment by gift card, crypto or wire", 4),
    (#"(send|reply with|text|confirm|verify|provide|share|enter|need|give us|what is|what's|photo of)\b.{0,40}\b(ssn|social security|bank (login|password|username)|(username|login) and password|online banking|routing number|account number|debit card|\bpin\b|one[- ]time (code|passcode)|verification code|\botp\b)"#,
     "Asks for your SSN, PIN or bank login by text", 4),
    (#"(stop|save|prevent) (your )?foreclosure|payments? to us instead|instead of (paying )?your (lender|bank|servicer)|stop (making |paying )?your (mortgage |bank )?payments|stop paying your (bank|lender|mortgage)"#,
     "Offers to stop a foreclosure if you pay them instead", 4),
    (#"\bCONGRAT|\bWINNER\b|YOU('| HA)VE WON|you(’|'| ha)ve been selected|you (were|are) selected|pre-?approved.{0,40}(claim|click|release)"#, "Prize-style language", 1),
  ]
  static let tooGoodApr = 3.5

  /// "We will never ask for a gift card" is a warning, not a request.
  static func matchesNotNegated(_ pattern: String, _ text: String) -> Bool {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive, .dotMatchesLineSeparators]) else { return false }
    let ns = text as NSString
    for m in re.matches(in: text, range: NSRange(location: 0, length: ns.length)) {
      let b0 = max(0, m.range.location - 40)
      let before = ns.substring(with: NSRange(location: b0, length: m.range.location - b0))
      let sentence = before.components(separatedBy: CharacterSet(charactersIn: ".!?\n")).last ?? before
      if !has(#"\b(never|not|no one|nobody|won'?t|don'?t|doesn'?t)\b"#, sentence) { return true }
    }
    return false
  }

  /// Same scoring as src/engine/scamRules.ts, including "too good": a rate far below the market.
  static func scamReasons(_ text: String, marketLow: Double? = nil, knownNames: [String] = []) -> [String] {
    var strong: [(String, Int)] = []
    for (pattern, label, weight) in scamSigns where matchesNotNegated(pattern, text) { strong.append((label, weight)) }
    let floor = marketLow.map { min(tooGoodApr, $0 - 2) } ?? tooGoodApr
    if let r = rate(text), r <= floor { strong.append(("Rate is far below anything on the market", 2)) }
    else if has(#"\b0(?:\.0+)?\s?%\s*(apr|interest|financing)\b"#, text) { strong.append(("Rate is far below anything on the market", 2)) }
    if strong.isEmpty { return [] }
    // "No licence number" alone is normal for a text from a loan officer: it only counts with another sign.
    let lower = text.lowercased()
    let fromKnown = knownNames.contains { $0.count >= 3 && lower.contains($0.lowercased()) }
    let hasLicence = has(#"\bnmls\b|licen[cs]e\s*(no\.?|number|#)?\s*:?\s*\d{3,}"#, text)
    let all = (!hasLicence && !fromKnown) ? strong + [("No lender name or licence number", 1)] : strong
    return all.reduce(0) { $0 + $1.1 } >= 5 ? all.map { $0.0 } : []
  }

  // Rate mentions (port of src/engine/rates.ts): the walk-away rate however it is typed:
  // "6.25%", "6.25", "six and a quarter", "six point two five", "6¼%", "6 1/4%", "625 bps".
  static let ones: [String: Int] = [
    "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
    "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16, "seventeen": 17,
    "eighteen": 18, "nineteen": 19, "twenty": 20,
  ]
  static let digitWords: [String: Int] = ["zero": 0, "oh": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9]
  static let fractionWords: [String: Double] = [
    "a quarter": 0.25, "one quarter": 0.25, "a half": 0.5, "one half": 0.5, "three quarters": 0.75,
    "an eighth": 0.125, "one eighth": 0.125, "three eighths": 0.375, "five eighths": 0.625, "seven eighths": 0.875,
  ]
  static let fractionChars: [String: Double] = ["¼": 0.25, "½": 0.5, "¾": 0.75, "⅛": 0.125, "⅜": 0.375, "⅝": 0.625, "⅞": 0.875]
  static let percentRE = #"\s?(?:%|percent\b|per cent\b)"#
  static let notRateAfter = #"^\s?(?:k\b|dollars?|bucks|a month|per month|/\s?mo|months?|mos?\b|years?|yrs?|points?|pts?\b|square|sq\b|miles?|hours?|hrs?|days?|weeks?|minutes?|mins?|am\b|pm\b|o'?clock)"#

  static func groups(_ pattern: String, _ text: String) -> [[String]] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { m in
      (0..<m.numberOfRanges).map { i in m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i)) }
        + [String(m.range.location + m.range.length)]
    }
  }

  static func rateMentions(_ text: String) -> [Double] {
    var out: [Double] = []
    func add(_ n: Double) { if n > 0 && n < 30 { out.append((n * 1000).rounded() / 1000) } }
    for g in groups(#"(\d{1,2})\s?([¼½¾⅛⅜⅝⅞])"#, text) { add((Double(g[1]) ?? 0) + (fractionChars[g[2]] ?? 0)) }
    for g in groups(#"(?<![\d/])(\d{1,2})\s+(?:and\s+)?([1357])/([248])(?![\d/])"#, text) {
      add((Double(g[1]) ?? 0) + (Double(g[2]) ?? 0) / (Double(g[3]) ?? 1))
    }
    for g in groups(#"(?<![\d.,$])(\d{3,4})\s?(?:basis points?|bps|bp)\b"#, text) { add((Double(g[1]) ?? 0) / 100) }
    let onesRE = ones.keys.joined(separator: "|"), digitRE = digitWords.keys.joined(separator: "|")
    let fracRE = "a quarter|one quarter|a half|one half|three[- ]quarters|an eighth|one[- ]eighth|three[- ]eighths|five[- ]eighths|seven[- ]eighths"
    let wordsRE = "\\b(\(onesRE))(?:\\s+and\\s+(\(fracRE))|\\s+point\\s+((?:\(digitRE))(?:[\\s-]+(?:\(digitRE))){0,2}))?(\(percentRE))?"
    for g in groups(wordsRE, text) {
      guard let whole = ones[g[1].lowercased()] else { continue }
      if !g[2].isEmpty { add(Double(whole) + (fractionWords[g[2].lowercased().replacingOccurrences(of: "-", with: " ")] ?? 0)) }
      else if !g[3].isEmpty {
        let ds = g[3].lowercased().components(separatedBy: CharacterSet(charactersIn: " -")).filter { !$0.isEmpty }.map { String(digitWords[$0] ?? 0) }
        add(Double(whole) + (Double("0." + ds.joined()) ?? 0))
      } else if !g[4].isEmpty { add(Double(whole)) }
    }
    let ns = text as NSString
    for g in groups(#"(?<![\d.,$/])(\d{1,2}(?:\.\d{1,3})?)(?![\d¼½¾⅛⅜⅝⅞]|\s?/)("# + percentRE + #")?"#, text) {
      let hasPct = !g[2].isEmpty
      if !hasPct && !g[1].contains(".") { continue }
      let end = Int(g.last ?? "0") ?? 0
      if !hasPct && has(notRateAfter, ns.substring(from: min(end, ns.length))) { continue }
      if let v = Double(g[1]) { add(v) }
    }
    return out
  }

  /// One sentence comparing their rate with today's range, as the web verdict says it.
  static func rangeLine(_ rate: Double, low: Double, high: Double) -> String {
    if rate > high + 0.0005 { return "Above today's \(pct(low))–\(pct(high))." }
    if rate < low - 0.0005 { return "Below today's \(pct(low))–\(pct(high)). Check the fees and points." }
    return "Inside today's \(pct(low))–\(pct(high))."
  }

  // Mortgage rates come in eighths: 6.375% stays 6.375%.
  static func pct(_ v: Double) -> String { String(format: Int((v * 1000).rounded()) % 10 != 0 ? "%.3f%%" : "%.2f%%", v) }
  static func money(_ v: Double) -> String {
    let f = NumberFormatter(); f.numberStyle = .decimal; f.maximumFractionDigits = 0; f.roundingMode = .halfUp
    return "$" + (f.string(from: NSNumber(value: v)) ?? String(Int(v)))
  }
  /// Midpoint of target and walk-away, rounded down to 0.05, always below the walk-away.
  static func finalRate(_ l: PackLimits) -> Double {
    guard l.maxRate > l.targetRate else { return l.targetRate }
    let mid = floor(((l.targetRate + l.maxRate) / 2) * 20 + 1e-9) / 20
    return (mid >= l.maxRate || mid < l.targetRate) ? l.targetRate : mid
  }

  struct Reply { let tone: String; let text: String; let reveals: String }

  static func replies(deal: PackDeal, theirFees: Double?, teaser: TeaserInfo? = nil) -> [Reply] {
    guard let l = deal.limits else { return [] }
    let name = deal.contact?.split(separator: " ").first.map(String.init)
    let thanks = name.map { "Thanks \($0)!" } ?? "Thanks!"
    let fees = theirFees.map { money(min($0, l.maxFees)) }
    let useQuote = deal.reveal.competingQuote && (deal.quote?.rate ?? 99) <= l.targetRate + 0.0005
    let ask = useQuote ? min(deal.quote?.rate ?? l.targetRate, l.targetRate) : l.targetRate
    let nothing = "Reveals: nothing private"

    // A teaser's low number is not a price: every reply asks for a fixed rate instead.
    if let tz = teaser, deal.loanType != "auto" {
      let fixed = fixedLabel(deal.termMonths)
      let withFees = fees.map { " with \($0) in fees" } ?? ""
      let friendly = "\(thanks) That rate only lasts \(tz.period), and I'm only looking at a \(fixed). Could you do \(pct(ask)) fixed\(withFees)?"
      let firm = "I'm not taking a rate that resets after \(tz.period). I'm ready to lock a \(fixed) today at \(pct(ask))\(withFees). Can you do that?"
      let last = "\(pct(finalRate(l))) on a \(fixed)\(withFees) is as far as I can go. A rate that can reset doesn't work for me."
      return [Reply(tone: "FRIENDLY", text: friendly, reveals: nothing), Reply(tone: "FIRM", text: firm, reveals: nothing), Reply(tone: "FINAL OFFER", text: last, reveals: nothing)]
    }

    let friendly: String
    if useQuote, let q = deal.quote {
      friendly = "\(thanks) I have a \(q.written ? "written " : "")\(pct(q.rate)) elsewhere. Can you match it\(fees.map { " and bring fees to \($0)" } ?? "")?"
    } else {
      friendly = "\(thanks) Could you get to \(pct(ask))\(fees.map { " and bring fees to \($0)" } ?? "")?"
    }
    let firm = fees.map { "I'm ready to lock today at \(pct(ask)) with \($0) in fees. Can you do that?" } ?? "I'm ready to lock today at \(pct(ask)). Can you do that?"
    let last = fees.map { "\(pct(finalRate(l))) with \($0) in fees is as far as I can go. If that works, send the lock." } ?? "\(pct(finalRate(l))) is as far as I can go. If that works, send the lock."
    return [
      Reply(tone: "FRIENDLY", text: friendly, reveals: useQuote ? "Reveals: your competing quote" : nothing),
      Reply(tone: "FIRM", text: firm, reveals: nothing),
      Reply(tone: "FINAL OFFER", text: last, reveals: nothing),
    ]
  }

  /// The number check from the leak guard: does this text name the walk-away rate?
  static func leaksWalkAway(_ text: String, limits: PackLimits) -> Bool {
    guard abs(limits.maxRate - limits.targetRate) > 0.0005 else { return false }
    return rateMentions(text).contains { abs($0 - limits.maxRate) < 0.0005 }
  }

  // MARK: Check (port of src/engine/verdict.ts)

  static func check(_ text: String, deal: PackDeal?) -> Card {
    let scam = scamReasons(text, marketLow: deal?.range?.low, knownNames: [deal?.lender, deal?.contact].compactMap { $0 })
    if !scam.isEmpty {
      return Card(tone: .danger, tag: "LIKELY SCAM", headline: "Don't reply", detail: "Don't tap the link, and don't send money or codes.", bullets: scam)
    }
    guard let theirRate = Rules.rate(text) else {
      return Card(tone: .neutral, tag: "NEEDS INFO", headline: "Not enough to judge yet", detail: "No rate in this message. Ask for the rate, APR, fees and term in writing.")
    }
    if let tz = teaser(text) { return teaserCard(tz, deal: deal) }
    var parts: [String] = []
    var over = false
    if let r = deal?.range {
      let line = rangeLine(theirRate, low: r.low, high: r.high)
      if line.hasPrefix("Above") { over = true }
      parts.append(line)
    }
    if let l = deal?.limits {
      if theirRate > l.maxRate + 0.0005 { over = true; parts.append("The rate is over your limit.") }
      if let f = fees(text), f > l.maxFees + 0.5 { over = true; parts.append("Fees are \(money(f - l.maxFees)) over your limit.") }
      if !over { parts.append("Within your limits.") }
    }
    if over { return Card(tone: .warn, tag: "OVERPRICED", big: pct(theirRate), headline: "Real offer, but overpriced", detail: parts.joined(separator: " ")) }
    if deal?.range == nil && deal?.limits == nil {
      return Card(tone: .neutral, tag: "NOT COMPARED YET", big: pct(theirRate), headline: "Real offer", detail: "Set your limits in the Quotekey app to see whether this is a good price.")
    }
    return Card(tone: .ok, tag: "LOOKS FAIR", big: pct(theirRate), headline: "Competitive offer", detail: parts.joined(separator: " "))
  }

  // MARK: Teaser rates (port of src/engine/teaser.ts)

  struct TeaserInfo { let introRate: Double; let introMonths: Int; let period: String; let laterRate: Double?; let capRate: Double; let capAssumed: Bool }
  struct TeaserMath { let intro: Double; let cap: Double; let later: Double?; let jump: Double }

  /// CFPB: the lifetime cap on an ARM is most commonly 5 percentage points above the start rate.
  static let commonCap = 5.0
  static let teaserMaxMonths = 36
  static let numWord: [String: Int] = [
    "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9, "ten": 10,
    "eleven": 11, "twelve": 12, "eighteen": 18, "twenty-four": 24, "thirty-six": 36,
  ]
  static let nRE = #"(\d{1,2}|one|two|three|four|five|six|seven|eight|nine|ten|eleven|twelve|eighteen|twenty-four|thirty-six)"#
  static let unitRE = #"(years?|yrs?|months?|mos?)\b"#
  static let periodFirst: String = #"\b(?:first|initial|opening|intro(?:ductory)?)\s+(?:"# + nRE + #"[\s-]+)?"# + unitRE
  static let periodYearOne: String = #"\b(?:for\s+)?(?:year|yr)\s+(one|1)\b"#
  static let periodAfter: String = #"\bafter\s+(?:the\s+)?(?:first\s+)?(?:"# + nRE + #"[\s-]+)?"# + unitRE
  static let periodForThen: String = #"\bfor\s+(?:the\s+next\s+)?"# + nRE + #"[\s-]+"# + unitRE + #"(?=[^.]{0,40}\b(?:then|after(?:wards?| that)?|thereafter)\b)"#
  static let changeRE = #"\b(adjusts?|adjusting|adjustable|variable|floats?|floating|resets?|re-?prices?|moves? with|changes? with|tied to|indexed|index|market rate|go(?:es)? up|can rise|could rise|may rise|can change|could change|may change|will change|sofr)\b"#
  static let explicitRE = #"\b(teaser|intro(?:ductory)? rate|starter rate|promo(?:tional)? rate|starting rate)\b"#
  static let lifeFixedRE = #"\bfixed (for|over) (the )?(life|whole|full|entire)|\bfixed for (30|15|20|10) years\b|\bnever (adjusts|changes)\b"#
  static let negatedRE = #"\b(not|never|no|won[’']?t|doesn[’']?t|isn[’']?t|don[’']?t|without)\s+(\w+\s+)?$"#
  static let capAbsRE = #"\b(?:capped at|cap(?:s|ped)? out at|never (?:go(?:es)? )?(?:above|over|higher than)|no higher than|max(?:imum)?(?: rate)?(?: of| is|:)?)\s*(\d{1,2}(?:\.\d{1,3})?)\s?%"#
  static let capPtsRE1 = #"\b(\d(?:\.\d{1,3})?)\s?(?:%|percent|points?|pts?)\s+(?:lifetime\s+)?cap\b"#
  static let capPtsRE2 = #"\b(?:lifetime\s+)?cap\s+(?:of|is)\s+(\d(?:\.\d{1,3})?)\s?(?:%|percent|points?|pts?)"#

  struct Hit { let loc: Int; let end: Int; let g: [String] }
  static func hits(_ pattern: String, _ text: String) -> [Hit] {
    guard let re = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
    let ns = text as NSString
    return re.matches(in: text, range: NSRange(location: 0, length: ns.length)).map { (m: NSTextCheckingResult) -> Hit in
      let g: [String] = (0..<m.numberOfRanges).map { i in m.range(at: i).location == NSNotFound ? "" : ns.substring(with: m.range(at: i)) }
      return Hit(loc: m.range.location, end: m.range.location + m.range.length, g: g)
    }
  }

  static func unitMonths(_ n: String, _ unit: String) -> Int {
    let count: Int = n.isEmpty ? 1 : (Int(n) ?? numWord[n.lowercased()] ?? 1)
    return unit.lowercased().hasPrefix("y") ? count * 12 : count
  }
  static func periodWords(_ m: Int) -> String {
    if m == 12 { return "the first year" }
    if m % 12 == 0 { return "the first \(m / 12) years" }
    if m == 1 { return "the first month" }
    return "the first \(m) months"
  }
  static func fixedLabel(_ term: Double?) -> String {
    if let t = term, t >= 120, Int(t) % 12 == 0 { return "\(Int(t) / 12)-year fixed" }
    return "fixed rate"
  }

  /// "3% for the first year, then it adjusts": a low rate that lasts a short time, then moves.
  static func teaser(_ raw: String) -> TeaserInfo? {
    let t = raw.replacingOccurrences(of: "\u{00A0}", with: " ").replacingOccurrences(of: "[\u{2010}-\u{2015}]", with: "-", options: .regularExpression)
    let explicit = has(explicitRE, t)
    if has(lifeFixedRE, t) && !explicit { return nil }

    var period: (months: Int, loc: Int)? = nil
    let periods: [(String, Bool)] = [(periodFirst, false), (periodYearOne, true), (periodAfter, false), (periodForThen, false)]
    for (pattern, isYearOne) in periods {
      guard let h = hits(pattern, t).first else { continue }
      let months = isYearOne ? 12 : unitMonths(h.g[1], h.g[2])
      if period == nil || h.loc < period!.loc { period = (months, h.loc) }
    }
    guard let per = period, per.months >= 1, per.months <= teaserMaxMonths else { return nil }

    var pcts: [(v: Double, loc: Int, end: Int)] = []
    for h in hits(#"(\d{1,2}(?:\.\d{1,3})?)\s?(?:%|percent\b)"#, t) {
      if let v = Double(h.g[1]), v > 0, v < 30 { pcts.append((v: v, loc: h.loc, end: h.end)) }
    }
    if pcts.isEmpty { return nil }

    // "capped at 9%" is a ceiling; "a 5-point lifetime cap" is points above the start rate.
    let absHit = hits(capAbsRE, t).first
    let ptsHit = hits(capPtsRE1, t).first ?? hits(capPtsRE2, t).first
    let capAbs: Double? = absHit.flatMap { Double($0.g[1]) }
    let capPts: Double? = capAbs == nil ? ptsHit.flatMap { Double($0.g[1]) } : nil
    let capLocs: [Int] = [absHit?.loc, ptsHit?.loc].compactMap { $0 }
    let usable = pcts.filter { p in !capLocs.contains { c in p.loc >= c && p.loc <= c + 40 } }
    guard !usable.isEmpty else { return nil }

    // The intro rate is the percentage nearest the period phrase, preferring one before it.
    let before = usable.filter { $0.loc < per.loc && per.loc - $0.end < 90 }
    var intro = usable[0]
    if let b = before.last { intro = b } else {
      for p in usable where abs(p.loc - per.loc) < abs(intro.loc - per.loc) { intro = p }
    }

    // "then 7.5%", "after that it goes to 7.5%".
    let ns = t as NSString
    var later: Double? = nil
    for p in usable where p.loc > per.loc && p.v > intro.v && p.loc - per.loc < 120 {
      let between = ns.substring(with: NSRange(location: per.loc, length: p.loc - per.loc))
      if has(#"\b(then|after|goes? to|rises? to|resets? to|becomes)\b"#, between) { later = p.v; break }
    }

    // Something has to say the rate changes afterwards, and not "it won't adjust".
    var changes = later != nil ? 1 : 0
    for h in hits(changeRE, t) {
      let b0 = max(0, h.loc - 24)
      let lead = ns.substring(with: NSRange(location: b0, length: h.loc - b0))
      if !has(negatedRE, lead) { changes += 1 }
    }
    if changes == 0 && !explicit { return nil }

    let assumed = capAbs == nil && capPts == nil
    var cap: Double = capAbs ?? (intro.v + (capPts ?? commonCap))
    if cap <= intro.v { cap = intro.v + commonCap }
    if let l = later, l > cap { cap = l }
    return TeaserInfo(introRate: intro.v, introMonths: per.months, period: periodWords(per.months), laterRate: later, capRate: (cap * 100).rounded() / 100, capAssumed: assumed)
  }

  static func payment(_ principal: Double, _ ratePct: Double, _ months: Double) -> Double {
    guard principal > 0, months > 0 else { return 0 }
    let r = ratePct / 100 / 12
    if r == 0 { return principal / months }
    let f = pow(1 + r, months)
    return principal * r * f / (f - 1)
  }
  static func balanceAfter(_ principal: Double, _ ratePct: Double, _ months: Double, _ paid: Double) -> Double {
    let r = ratePct / 100 / 12
    let pmt = payment(principal, ratePct, months)
    if r == 0 { return principal - pmt * paid }
    let f = pow(1 + r, paid)
    return principal * f - pmt * (f - 1) / r
  }
  static func teaserMath(_ t: TeaserInfo, amount: Double?, term: Double?) -> TeaserMath? {
    guard let a = amount, a > 0, let n = term, n > Double(t.introMonths) else { return nil }
    let k = Double(t.introMonths)
    let intro = payment(a, t.introRate, n)
    let balance = balanceAfter(a, t.introRate, n, k)
    let cap = payment(balance, t.capRate, n - k)
    let later: Double? = t.laterRate.map { payment(balance, $0, n - k) }
    return TeaserMath(intro: intro, cap: cap, later: later, jump: cap - intro)
  }

  static func teaserCard(_ t: TeaserInfo, deal: PackDeal?) -> Card {
    let m = teaserMath(t, amount: deal?.amount, term: deal?.termMonths)
    let fixed = fixedLabel(deal?.termMonths)
    var bullets: [String] = []
    if t.capAssumed {
      bullets.append("\(pct(t.capRate)) is the start rate plus 5 points, the most common lifetime cap. Ask for this loan's caps in writing.")
    } else {
      bullets.append("The message gives \(pct(t.capRate)) as the most it can reach.")
    }
    if let r = deal?.range {
      bullets.append("Compare it with a \(fixed) quote. Today's range is \(pct(r.low))–\(pct(r.high)), and a fixed rate never changes.")
    } else {
      bullets.append("Ask for a \(fixed) quote to compare. It starts higher and never changes.")
    }
    var compare: Compare? = nil
    if let m = m {
      let after = t.period.replacingOccurrences(of: "the ", with: "").uppercased()
      compare = Compare(leftLabel: "NOW", leftValue: "\(money(m.intro))/mo", rightLabel: "AFTER \(after) · \(pct(t.capRate))", rightValue: "up to \(money(m.cap))/mo")
    }
    let detail = "\(pct(t.introRate)) lasts only \(t.period). After that the rate moves with the market."
    return Card(tone: .warn, tag: "TEASER RATE", big: pct(t.introRate), headline: "Low now, higher later", detail: detail, compare: compare, bullets: bullets)
  }

  // MARK: Explain (port of src/engine/explain.ts and prompts.ts)

  static func teaserFacts(_ t: TeaserInfo, deal: PackDeal?) -> [String] {
    let m = teaserMath(t, amount: deal?.amount, term: deal?.termMonths)
    var f = ["The \(pct(t.introRate)) rate lasts \(t.period) (\(t.introMonths) months)."]
    if let m = m { f.append("Payment now: about \(money(m.intro)) a month.") }
    if t.capAssumed {
      f.append("The most common lifetime cap is 5 points above the start rate, so the rate could reach \(pct(t.capRate)).")
    } else {
      f.append("The message says the rate can reach \(pct(t.capRate)).")
    }
    if let m = m { f.append("At \(pct(t.capRate)) after \(t.period), the payment would be about \(money(m.cap)) a month, \(money(m.jump)) more.") }
    if let lr = t.laterRate, let lp = m?.later { f.append("The message says it moves to \(pct(lr)): about \(money(lp)) a month.") }
    return f
  }

  static func teaserLines(_ t: TeaserInfo, deal: PackDeal?) -> [String] {
    let m = teaserMath(t, amount: deal?.amount, term: deal?.termMonths)
    var out = ["\(pct(t.introRate)) lasts only \(t.period). Then the rate resets to a market index plus the lender's margin, so it can rise."]
    if let m = m { out.append("Payment now: about \(money(m.intro))/mo. At \(pct(t.capRate)) it would be about \(money(m.cap))/mo, \(money(m.jump)) more every month.") }
    if t.capAssumed {
      out.append("Caps limit each rise and the total. The most common lifetime cap is 5 points. Ask for this loan's caps in writing.")
    } else {
      out.append("The message says the rate can reach \(pct(t.capRate)). Ask for every cap in writing.")
    }
    out.append("A fixed rate starts higher but never changes. Ask for a \(fixedLabel(deal?.termMonths)) quote to compare.")
    return out
  }

  static func explainPrompt(_ message: String, facts: [String]?) -> String {
    var lines = ["Explain this loan message to someone with no finance background."]
    if let f = facts, !f.isEmpty {
      lines.append("This offer has a low starting rate that only lasts a short time, then the rate changes with the market.")
      lines.append("Write four short lines, each under 25 words, each starting with \"- \":")
      lines.append("when the low rate ends; that the new rate is a market index plus the lender's margin, so it can rise;")
      lines.append("how much the payment could go up, using the facts below; and why a fixed rate is safer to compare against.")
      lines.append("Facts worked out on the phone. Use these numbers exactly and do not add others:")
      lines.append(contentsOf: f.map { "* " + $0 })
    } else {
      lines.append("Write three or four short lines, each under 25 words, each starting with \"- \".")
      lines.append("Say what is being offered, what each term means, and one question worth asking.")
    }
    lines.append("Do not say whether to accept it.")
    lines.append("-----")
    lines.append(String(message.prefix(1800)))
    lines.append("-----")
    return lines.joined(separator: "\n")
  }

  /// A model's answer as at most four short lines.
  static func bullets(_ answer: String) -> [String] {
    var out: [String] = []
    for raw in answer.components(separatedBy: .newlines) {
      var l = raw.replacingOccurrences(of: #"^\s*(?:[-*•]|\d+[.)])\s*"#, with: "", options: .regularExpression)
      l = l.replacingOccurrences(of: "**", with: "").trimmingCharacters(in: .whitespaces)
      if l.count > 8 && l.count < 320 && out.count < 4 { out.append(l) }
    }
    return out
  }

  static func numberTokens(_ s: String) -> [String] {
    hits(#"\$\s?\d[\d,]*(?:\.\d+)?|\d+(?:\.\d+)?\s?%"#, s).map { (h: Hit) -> String in
      var x = h.g[0].replacingOccurrences(of: #"[,$%\s]"#, with: "", options: .regularExpression)
      if x.contains(".") {
        while x.hasSuffix("0") { x.removeLast() }
        if x.hasSuffix(".") { x.removeLast() }
      }
      return x
    }
  }

  /// True when every rate and dollar figure the model wrote was in the facts or the message.
  static func keepsNumbers(_ lines: [String], facts: [String], message: String) -> Bool {
    var allowed = Set<String>(["5"])
    for s in facts + [message] { allowed.formUnion(numberTokens(s)) }
    return lines.allSatisfy { l in numberTokens(l).allSatisfy { allowed.contains($0) } }
  }

  static let glossaryItems: [(String, String)] = [
    (#"\bapr\b"#, "APR: the yearly cost of the loan with most fees folded in. Compare APR to APR, not APR to rate."),
    (#"\bpoints?\b"#, "Points: a fee paid upfront to get a lower rate. One point is 1% of the loan."),
    (#"\block\b"#, "Rate lock: a promise to hold this rate until a set date. If it lapses, the rate can change."),
    (#"\bfixed\b"#, "Fixed: the rate stays the same for the whole loan."),
    (#"\barm\b|adjustable"#, "ARM: the rate is fixed for a few years, then moves with the market."),
    (#"closing costs?"#, "Closing costs: all fees due at signing: the lender, title, appraisal and prepaid items."),
    (#"\bfees?\b"#, "Fees: ask which fees are the lender's own. Those are the ones you can negotiate."),
  ]

  static func glossary(_ text: String, deal: PackDeal?) -> [String] {
    var out: [String] = []
    if let r = rate(text), let d = deal, d.amount > 0, d.termMonths > 0 {
      let p = payment(d.amount, r, d.termMonths)
      out.append("\(pct(r)) on \(money(d.amount)) over \(Int(d.termMonths)) months is about \(money(p)) a month.")
    }
    for (pattern, line) in glossaryItems where out.count < 5 && has(pattern, text) { out.append(line) }
    if out.isEmpty { out.append("There are no loan terms in this message to explain yet. Ask for the rate, APR, fees and term in writing.") }
    return out
  }
}

// MARK: - On-device model (optional)

enum OnDevice {
  /// One call, not streamed. Returns (text, nil) or (nil, reason).
  static func respondDetailed(_ prompt: String) async -> (String?, String?) {
    #if canImport(FoundationModels)
    if #available(iOS 26.0, *) {
      let availability = SystemLanguageModel.default.availability
      guard case .available = availability else { return (nil, "model unavailable: \(availability)") }
      do {
        return (try await LanguageModelSession().respond(to: prompt).content, nil)
      } catch {
        return (nil, "model error: \(error)")
      }
    }
    return (nil, "needs iOS 26")
    #else
    return (nil, "FoundationModels is not in this SDK")
    #endif
  }

  static func respond(_ prompt: String) async -> String? {
    return await respondDetailed(prompt).0
  }
}

// MARK: - Look

enum Tone { case ok, warn, danger, neutral, cloud }

/// What one result card shows. Built by Rules, drawn by the panel.
struct Compare { let leftLabel: String; let leftValue: String; let rightLabel: String; let rightValue: String }
struct Card {
  var tone: Tone = .neutral
  var tag: String = ""
  var big: String? = nil
  var headline: String = ""
  var detail: String = ""
  var compare: Compare? = nil
  var bullets: [String] = []
  var busy: Bool = false
}

/// The app's colors (src/ui/theme.ts), with dark-mode pairs.
enum Palette {
  static func hex(_ v: UInt32) -> UIColor {
    UIColor(red: CGFloat((v >> 16) & 0xFF) / 255, green: CGFloat((v >> 8) & 0xFF) / 255, blue: CGFloat(v & 0xFF) / 255, alpha: 1)
  }
  static func dyn(_ light: UInt32, _ dark: UInt32) -> UIColor {
    UIColor { traits in traits.userInterfaceStyle == .dark ? Palette.hex(dark) : Palette.hex(light) }
  }
  static let coral = hex(0xFF6B5C)
  static let ink = hex(0x1B201E)
  static let key = dyn(0xFFFFFF, 0x3A3D3C)
  static let text = dyn(0x1B201E, 0xF2F4F3)
  static let muted = dyn(0x5C6461, 0xA9B1AE)
  static let card = dyn(0xFFFFFF, 0x262A29)
  static func bg(_ t: Tone) -> UIColor {
    switch t {
    case .ok: return dyn(0xDCEFE3, 0x183A29)
    case .warn: return dyn(0xF6E7C1, 0x3E2F0D)
    case .danger: return dyn(0xF8D9D4, 0x46201B)
    case .cloud: return dyn(0xD6ECF5, 0x12313E)
    case .neutral: return card
    }
  }
  static func fg(_ t: Tone) -> UIColor {
    switch t {
    case .ok: return dyn(0x2F7A55, 0x7FD3A4)
    case .warn: return dyn(0x7F5200, 0xF2C66B)
    case .danger: return dyn(0xC8301F, 0xFF9C90)
    case .cloud: return dyn(0x0F5E7A, 0x8FD0EA)
    case .neutral: return text
    }
  }
  static func font(_ size: CGFloat, _ weight: UIFont.Weight, rounded: Bool = false) -> UIFont {
    let f = UIFont.systemFont(ofSize: size, weight: weight)
    guard rounded, let d = f.fontDescriptor.withDesign(.rounded) else { return f }
    return UIFont(descriptor: d, size: size)
  }
}

/// A label with padding, for the deal and source pills.
final class PillLabel: UILabel {
  var insets = UIEdgeInsets(top: 5, left: 10, bottom: 5, right: 10)
  override func drawText(in rect: CGRect) { super.drawText(in: rect.inset(by: insets)) }
  override var intrinsicContentSize: CGSize {
    let s = super.intrinsicContentSize
    return CGSize(width: s.width + insets.left + insets.right, height: s.height + insets.top + insets.bottom)
  }
}

// MARK: - The panel

final class KeyboardViewController: UIInputViewController {
  let stack = UIStackView()
  let dealChip = PillLabel()
  let badge = PillLabel()
  let scroll = UIScrollView()
  let content = UIStackView()
  let replyStack = UIStackView()
  var replies: [Rules.Reply] = []
  var currentSource = ""
  var pack: Pack?
  // Test bench for T1–T4 (KeyboardTests.swift). Hidden until the wrench in the header is tapped.
  let testRow = UIStackView()
  var testLog: [String] = []
  var t2Count = 0
  var t2Fails = 0
  var t2First: Date?

  /// The deal picked in the app.
  var activeDeal: PackDeal? {
    guard let p = pack else { return nil }
    return p.deals.first { $0.id == p.activeId } ?? p.deals.first
  }
  /// The deal the copied message is about, when it names a lender or contact from the pack.
  var matched: PackDeal?
  var deal: PackDeal? { matched ?? activeDeal }

  func dealFor(_ text: String) -> PackDeal? {
    guard let p = pack else { return nil }
    let lower = text.lowercased()
    let hits = p.deals.filter { d in
      if d.lender.count >= 3 && lower.contains(d.lender.lowercased()) { return true }
      if let c = d.contact, c.count >= 3, lower.contains(c.lowercased()) { return true }
      return false
    }
    // Two deals can name the same lender (one made by checking a message in the app, one set up
    // with limits). The one with locked limits wins.
    return hits.first { $0.limits != nil } ?? hits.first
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    pack = PackStore.load()

    stack.axis = .vertical
    stack.spacing = 8
    stack.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(stack)
    let height = view.heightAnchor.constraint(equalToConstant: 344)
    height.priority = UILayoutPriority(999)
    NSLayoutConstraint.activate([
      stack.topAnchor.constraint(equalTo: view.topAnchor, constant: 8),
      stack.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 8),
      stack.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -8),
      stack.bottomAnchor.constraint(equalTo: view.bottomAnchor, constant: -6),
      height,
    ])

    // Header: which deal's limits are loaded, what read the message, and the test bench.
    for p in [dealChip, badge] {
      p.font = Palette.font(13, .semibold)
      p.layer.cornerRadius = 13
      p.layer.masksToBounds = true
      p.lineBreakMode = .byTruncatingTail
    }
    dealChip.backgroundColor = Palette.card
    dealChip.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
    badge.setContentCompressionResistancePriority(.required, for: .horizontal)
    let tests = UIButton(type: .system)
    tests.setImage(UIImage(systemName: "wrench.and.screwdriver", withConfiguration: UIImage.SymbolConfiguration(pointSize: 13, weight: .semibold)), for: .normal)
    tests.tintColor = Palette.muted
    tests.accessibilityLabel = "Tests"
    tests.addTarget(self, action: #selector(tapTests), for: .touchUpInside)
    tests.widthAnchor.constraint(equalToConstant: 28).isActive = true
    let spacer = UIView()
    spacer.setContentHuggingPriority(.defaultLow, for: .horizontal)
    let header = UIStackView(arrangedSubviews: [dealChip, spacer, badge, tests])
    header.spacing = 6
    header.alignment = .center

    // The result area scrolls, so long answers never get cut off.
    scroll.alwaysBounceVertical = true
    scroll.setContentHuggingPriority(.defaultLow, for: .vertical)
    scroll.setContentCompressionResistancePriority(.defaultLow, for: .vertical)
    content.axis = .vertical
    content.spacing = 8
    content.translatesAutoresizingMaskIntoConstraints = false
    scroll.addSubview(content)
    NSLayoutConstraint.activate([
      content.topAnchor.constraint(equalTo: scroll.contentLayoutGuide.topAnchor),
      content.leadingAnchor.constraint(equalTo: scroll.contentLayoutGuide.leadingAnchor),
      content.trailingAnchor.constraint(equalTo: scroll.contentLayoutGuide.trailingAnchor),
      content.bottomAnchor.constraint(equalTo: scroll.contentLayoutGuide.bottomAnchor),
      content.widthAnchor.constraint(equalTo: scroll.frameLayoutGuide.widthAnchor),
    ])
    replyStack.axis = .vertical
    replyStack.spacing = 8

    let keys = UIStackView()
    keys.spacing = 6
    let globe = key("", #selector(nextKeyboard), symbol: "globe")
    globe.accessibilityLabel = "Next keyboard"
    globe.widthAnchor.constraint(equalToConstant: 50).isActive = true
    let check = key("Check", #selector(tapCheck), symbol: "checkmark.shield")
    let counter = key("Counter", #selector(tapCounter), hot: true, symbol: "arrowshape.turn.up.left")
    let explain = key("Explain", #selector(tapExplain), symbol: "text.bubble")
    for b in [globe, check, counter, explain] { keys.addArrangedSubview(b) }
    check.widthAnchor.constraint(equalTo: counter.widthAnchor).isActive = true
    explain.widthAnchor.constraint(equalTo: counter.widthAnchor).isActive = true
    buildTestRow()

    for v in [header, scroll, testRow, keys] { stack.addArrangedSubview(v) }
    showReady()
  }

  func key(_ title: String, _ action: Selector, hot: Bool = false, symbol: String? = nil) -> UIButton {
    var c = UIButton.Configuration.filled()
    c.baseBackgroundColor = hot ? Palette.coral : Palette.key
    c.baseForegroundColor = hot ? Palette.ink : Palette.text
    c.background.cornerRadius = 12
    c.contentInsets = NSDirectionalEdgeInsets(top: 4, leading: 2, bottom: 4, trailing: 2)
    // Icon above the word, so "Counter" fits on one line even on a small iPhone.
    if let s = symbol {
      c.image = UIImage(systemName: s, withConfiguration: UIImage.SymbolConfiguration(pointSize: 15, weight: .semibold))
      c.imagePlacement = .top
      c.imagePadding = 3
    }
    if !title.isEmpty {
      c.title = title
      c.titleLineBreakMode = .byTruncatingTail
      c.titleTextAttributesTransformer = UIConfigurationTextAttributesTransformer { incoming in
        var out = incoming
        out.font = Palette.font(13, .semibold)
        return out
      }
    }
    let b = UIButton(configuration: c)
    b.accessibilityLabel = title
    // A thin bottom shadow, like the system keys.
    b.layer.shadowColor = UIColor.black.cgColor
    b.layer.shadowOpacity = 0.18
    b.layer.shadowOffset = CGSize(width: 0, height: 1)
    b.layer.shadowRadius = 0
    b.heightAnchor.constraint(equalToConstant: 50).isActive = true
    b.addTarget(self, action: action, for: .touchUpInside)
    return b
  }

  // MARK: Drawing

  func label(_ text: String, _ font: UIFont, _ color: UIColor, kern: CGFloat = 0) -> UILabel {
    let l = UILabel()
    l.numberOfLines = 0
    if kern != 0 {
      l.attributedText = NSAttributedString(string: text, attributes: [.kern: kern, .font: font, .foregroundColor: color])
    } else {
      l.text = text
      l.font = font
      l.textColor = color
    }
    return l
  }

  func padded(_ inner: UIView, bg: UIColor, radius: CGFloat, inset: CGFloat) -> UIView {
    let box = UIView()
    box.backgroundColor = bg
    box.layer.cornerRadius = radius
    inner.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(inner)
    NSLayoutConstraint.activate([
      inner.topAnchor.constraint(equalTo: box.topAnchor, constant: inset - 2),
      inner.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: inset),
      inner.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -inset),
      inner.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -inset),
    ])
    return box
  }

  func bulletRow(_ text: String, color: UIColor) -> UIView {
    let dot = label("•", Palette.font(17, .heavy), color)
    dot.setContentHuggingPriority(.required, for: .horizontal)
    let row = UIStackView(arrangedSubviews: [dot, label(text, Palette.font(15, .regular), Palette.text)])
    row.spacing = 8
    row.alignment = .top
    return row
  }

  func compareView(_ c: Compare, tone: Tone) -> UIView {
    func tile(_ title: String, _ value: String, strong: Bool) -> UIView {
      let v = UIStackView(arrangedSubviews: [
        label(title, Palette.font(11, .heavy), strong ? Palette.fg(tone) : Palette.muted, kern: 0.6),
        label(value, Palette.font(18, .bold, rounded: true), strong ? Palette.fg(tone) : Palette.text),
      ])
      v.axis = .vertical
      v.spacing = 2
      return padded(v, bg: Palette.card, radius: 12, inset: 10)
    }
    let arrow = UIImageView(image: UIImage(systemName: "arrow.right", withConfiguration: UIImage.SymbolConfiguration(pointSize: 14, weight: .bold)))
    arrow.tintColor = Palette.fg(tone)
    arrow.setContentHuggingPriority(.required, for: .horizontal)
    let left = tile(c.leftLabel, c.leftValue, strong: false)
    let right = tile(c.rightLabel, c.rightValue, strong: true)
    let row = UIStackView(arrangedSubviews: [left, arrow, right])
    row.spacing = 8
    row.alignment = .center
    left.widthAnchor.constraint(equalTo: right.widthAnchor, multiplier: 0.72).isActive = true
    return row
  }

  func cardView(_ c: Card) -> UIView {
    let fg = Palette.fg(c.tone)
    let v = UIStackView()
    v.axis = .vertical
    v.spacing = 6
    if !c.tag.isEmpty { v.addArrangedSubview(label(c.tag, Palette.font(12, .heavy), fg, kern: 0.8)) }
    if c.big != nil || !c.headline.isEmpty {
      let row = UIStackView()
      row.spacing = 10
      row.alignment = .firstBaseline
      if let big = c.big {
        let b = label(big, Palette.font(30, .bold, rounded: true), fg)
        b.setContentHuggingPriority(.required, for: .horizontal)
        b.setContentCompressionResistancePriority(.required, for: .horizontal)
        row.addArrangedSubview(b)
      }
      if !c.headline.isEmpty { row.addArrangedSubview(label(c.headline, Palette.font(18, .bold), c.tone == .neutral ? Palette.text : fg)) }
      v.addArrangedSubview(row)
    }
    if c.busy || !c.detail.isEmpty {
      let row = UIStackView()
      row.spacing = 10
      row.alignment = .center
      if c.busy {
        let spin = UIActivityIndicatorView(style: .medium)
        spin.color = fg
        spin.startAnimating()
        row.addArrangedSubview(spin)
      }
      if !c.detail.isEmpty { row.addArrangedSubview(label(c.detail, Palette.font(16, .regular), Palette.text)) }
      v.addArrangedSubview(row)
    }
    if let cmp = c.compare {
      v.setCustomSpacing(10, after: v.arrangedSubviews.last ?? v)
      v.addArrangedSubview(compareView(cmp, tone: c.tone))
    }
    for b in c.bullets { v.addArrangedSubview(bulletRow(b, color: fg)) }
    return padded(v, bg: Palette.bg(c.tone), radius: 16, inset: 14)
  }

  func replyCard(_ r: Rules.Reply, index: Int) -> UIView {
    let tone: Tone = r.tone == "FRIENDLY" ? .ok : r.tone == "FIRM" ? .cloud : .warn
    let box = UIControl()
    box.backgroundColor = Palette.card
    box.layer.cornerRadius = 14
    box.layer.borderWidth = 1.5
    box.layer.borderColor = Palette.fg(tone).withAlphaComponent(0.35).cgColor
    box.tag = index
    box.isAccessibilityElement = true
    box.accessibilityTraits = .button
    box.accessibilityLabel = "\(r.tone.capitalized) reply"
    box.accessibilityValue = r.text
    let insert = UIImageView(image: UIImage(systemName: "arrow.up.circle.fill", withConfiguration: UIImage.SymbolConfiguration(pointSize: 20, weight: .semibold)))
    insert.tintColor = Palette.coral
    let top = UIStackView(arrangedSubviews: [label(r.tone, Palette.font(12, .heavy), Palette.fg(tone), kern: 0.8), UIView(), insert])
    top.alignment = .center
    let v = UIStackView(arrangedSubviews: [top, label(r.text, Palette.font(16, .medium), Palette.text), label(r.reveals, Palette.font(13, .regular), Palette.muted)])
    v.axis = .vertical
    v.spacing = 5
    v.isUserInteractionEnabled = false
    v.translatesAutoresizingMaskIntoConstraints = false
    box.addSubview(v)
    NSLayoutConstraint.activate([
      v.topAnchor.constraint(equalTo: box.topAnchor, constant: 10),
      v.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 12),
      v.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -12),
      v.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -10),
    ])
    box.addTarget(self, action: #selector(insertReply(_:)), for: .touchUpInside)
    box.addTarget(self, action: #selector(pressDown(_:)), for: [.touchDown, .touchDragEnter])
    box.addTarget(self, action: #selector(pressUp(_:)), for: [.touchUpInside, .touchUpOutside, .touchCancel, .touchDragExit])
    return box
  }

  @objc func pressDown(_ sender: UIControl) { sender.alpha = 0.55 }
  @objc func pressUp(_ sender: UIControl) { sender.alpha = 1 }

  func pill(_ symbol: String, _ text: String, color: UIColor) -> NSAttributedString {
    let out = NSMutableAttributedString()
    let cfg = UIImage.SymbolConfiguration(pointSize: 11, weight: .bold)
    if let img = UIImage(systemName: symbol, withConfiguration: cfg)?.withTintColor(color, renderingMode: .alwaysOriginal) {
      out.append(NSAttributedString(attachment: NSTextAttachment(image: img)))
      out.append(NSAttributedString(string: " "))
    }
    out.append(NSAttributedString(string: text))
    out.addAttributes([.font: Palette.font(13, .semibold), .foregroundColor: color], range: NSRange(location: 0, length: out.length))
    return out
  }

  func setSource(_ source: String) {
    currentSource = source
    badge.isHidden = source.isEmpty
    guard !source.isEmpty else { return }
    let tone: Tone = source == "On-device" ? .ok : source == "Tests" ? .cloud : .neutral
    let symbol = source == "On-device" ? "iphone" : source == "Tests" ? "wrench.and.screwdriver" : "lock.shield"
    badge.backgroundColor = Palette.bg(tone)
    badge.attributedText = pill(symbol, source, color: Palette.fg(tone))
  }

  func showCard(_ c: Card, source: String) {
    content.arrangedSubviews.forEach { $0.removeFromSuperview() }
    replyStack.arrangedSubviews.forEach { $0.removeFromSuperview() }
    replies = []
    content.addArrangedSubview(cardView(c))
    content.addArrangedSubview(replyStack)
    setSource(source)
    dealChip.attributedText = pill(deal == nil ? "lock.open" : "lock.fill", deal?.label ?? "No deal selected", color: Palette.text)
    scroll.setContentOffset(.zero, animated: false)
  }

  /// Plain status text (also used by the test bench).
  func show(_ text: String, source: String) {
    showCard(Card(detail: text), source: source)
  }

  // The keyboard process can outlive many visits to the app, so the limits are read again every
  // time the keyboard opens and before every button, not only when it first starts.
  override func viewWillAppear(_ animated: Bool) {
    super.viewWillAppear(animated)
    showReady()
  }

  func reloadPack() {
    pack = PackStore.load() ?? pack
  }

  /// What to do when this keyboard has no limits: either none are locked in the app yet, or this
  /// build can't read the shared keychain (common with sideloaded builds) and needs the pack code.
  func limitsMissingCard() -> Card {
    if pack != nil {
      // Limits belong to one deal, so say which deal is missing them.
      if let d = deal {
        return Card(tone: .warn, tag: "NO LIMITS FOR THIS DEAL", headline: "Lock limits for \(d.label)", detail: "This message is from \(d.lender). In the Quotekey app, open that deal → Limits → Lock limits. Then come back here.")
      }
      return Card(tone: .warn, tag: "NO LIMITS YET", headline: "Lock your limits in the app", detail: "Quotekey app → Limits → enter a PIN → Lock limits. Then come back here.")
    }
    let why: String
    switch PackStore.keychainStatus {
    case -34018: why = "This build can't share the keychain with the app (code -34018), so use the pack code."
    case -25300: why = "Nothing has been shared yet (code -25300)."
    default: why = "Keychain code \(PackStore.keychainStatus)."
    }
    let steps = "Open the Quotekey app once, so it can hand your limits to this keyboard, then come back here. If that doesn't do it: Keyboard tab → Copy pack code."
    return Card(tone: .warn, tag: "LIMITS NOT LOADED", headline: "Send your limits to this keyboard", detail: steps, bullets: [why])
  }

  func showReady() {
    // Pack import fallback (test T4): the app's Keyboard tab copies a code; opening the keyboard imports it.
    if hasFullAccess, let clip = UIPasteboard.general.string, clip.hasPrefix("SL1.") { _ = PackStore.importCode(clip) }
    reloadPack()
    matched = nil
    if deal?.limits == nil { return showCard(limitsMissingCard(), source: "") }
    showCard(Card(tone: .neutral, tag: "READY", headline: "Copy their message", detail: "Then tap Check, Counter or Explain. Your limits stay locked on this phone."), source: "")
  }

  func copied() -> String? {
    guard hasFullAccess else {
      showCard(Card(tone: .cloud, tag: "ONE SETTING", headline: "Turn on Allow Full Access", detail: "Quotekey needs it to read the message you copied. Nothing is sent anywhere."), source: "")
      return nil
    }
    guard let t = UIPasteboard.general.string, !t.isEmpty else {
      showCard(Card(tone: .neutral, tag: "NOTHING COPIED", headline: "Copy their message first", detail: "Press and hold the lender's text, tap Copy, then come back here."), source: "")
      return nil
    }
    if t.hasPrefix("SL1.") {
      if PackStore.importCode(t) {
        reloadPack()
        showCard(Card(tone: .ok, tag: "LIMITS IMPORTED", headline: "Now copy their message", detail: "Your limits from the Quotekey app are loaded."), source: "")
      } else {
        showCard(Card(tone: .neutral, tag: "NOTHING COPIED", headline: "Copy their message first"), source: "")
      }
      return nil
    }
    // A message from Summit uses Summit's limits, whichever deal is open in the app.
    matched = dealFor(t)
    return t
  }

  // MARK: Buttons

  @objc func nextKeyboard() { advanceToNextInputMode() }

  @objc func tapCheck() {
    reloadPack()
    // Text already typed in the box is the user's own reply: run the leak guard on it.
    if let typed = textDocumentProxy.documentContextBeforeInput, !typed.isEmpty, let l = deal?.limits, Rules.leaksWalkAway(typed, limits: l) {
      let why = "This gives away your walk-away rate. Once a lender knows the highest number you'll accept, that is usually the number you get."
      return showCard(Card(tone: .danger, tag: "HOLD ON", headline: "Don't send that yet", detail: why), source: "Offline rules")
    }
    guard let text = copied() else { return }
    showCard(Rules.check(text, deal: deal), source: "Offline rules")
  }

  @objc func tapCounter() {
    reloadPack()
    guard let text = copied() else { return }
    if !Rules.scamReasons(text, marketLow: deal?.range?.low, knownNames: [deal?.lender, deal?.contact].compactMap { $0 }).isEmpty {
      return showCard(Card(tone: .danger, tag: "LIKELY SCAM", headline: "No reply for this one", detail: "Quotekey doesn't write replies to scam messages. Don't tap the link."), source: "Offline rules")
    }
    guard let d = deal, d.limits != nil else { return showCard(limitsMissingCard(), source: "") }
    let tz = Rules.teaser(text)
    let list = Rules.replies(deal: d, theirFees: Rules.fees(text), teaser: tz)
    if tz != nil && d.loanType != "auto" {
      showCard(Card(tone: .warn, tag: "ASK FOR A FIXED RATE", headline: "Their low rate resets", detail: "Every reply asks for a fixed rate, inside your limits. Tap one to put it in the box. You press send."), source: "Offline rules")
    } else {
      showCard(Card(tone: .neutral, tag: "COUNTER", headline: "Pick a reply", detail: "Each one stays inside your limits. Tap one to put it in the box. You press send."), source: "Offline rules")
    }
    replies = list
    for (i, r) in list.enumerated() { replyStack.addArrangedSubview(replyCard(r, index: i)) }
  }

  @objc func insertReply(_ sender: UIControl) {
    guard sender.tag < replies.count else { return }
    let text = replies[sender.tag].text
    // Final gate: nothing that names the walk-away rate is ever typed for the user.
    if let l = deal?.limits, Rules.leaksWalkAway(text, limits: l) {
      return showCard(Card(tone: .danger, tag: "BLOCKED", headline: "That reply names your walk-away rate"), source: currentSource)
    }
    textDocumentProxy.insertText(text)
    showCard(Card(tone: .ok, tag: "FILLED IN", headline: "Read it, then press send", detail: "Quotekey checked it against your limits before typing it."), source: currentSource)
  }

  @objc func tapExplain() {
    reloadPack()
    guard let text = copied() else { return }
    let tz = Rules.teaser(text)
    let d = deal
    showCard(Card(tone: .cloud, tag: "IN PLAIN WORDS", detail: "Asking Apple's on-device model. Nothing leaves this phone.", busy: true), source: "On-device")
    Task { @MainActor in
      let facts: [String]? = tz.map { Rules.teaserFacts($0, deal: d) }
      let tone: Tone = tz != nil ? .warn : .cloud
      let tag = tz != nil ? "VARIABLE RATE, IN PLAIN WORDS" : "IN PLAIN WORDS"
      if let answer = await OnDevice.respond(Rules.explainPrompt(text, facts: facts)) {
        let lines = Rules.bullets(answer)
        // A model that changed the worked-out numbers is not shown; the rule lines are.
        let keeps = facts.map { Rules.keepsNumbers(lines, facts: $0, message: text) } ?? true
        if lines.count >= 2 && keeps {
          return self.showCard(Card(tone: tone, tag: tag, bullets: lines), source: "On-device")
        }
      }
      let lines = tz.map { Rules.teaserLines($0, deal: d) } ?? Rules.glossary(text, deal: d)
      self.showCard(Card(tone: tone, tag: tag, bullets: lines), source: "Offline rules")
    }
  }
}
