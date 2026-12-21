import Foundation

/// Exchange rates kept on the Mac, so «сколько будет 350 долларов в тенге» is answered at once and without the network.
/// Rates are units of a currency per one US dollar, as the public rates service gives them, and are refreshed in the background.
public struct CurrencyRates: Codable, Equatable, Sendable {
    public var date: Date
    public var perUSD: [String: Double]

    public init(date: Date, perUSD: [String: Double]) {
        self.date = date
        self.perUSD = perUSD
    }

    /// `amount` of `from` in `to`; nil when a rate is missing. Codes are the unit ids of tables.json («kzt»).
    public func convert(_ amount: Double, from: String, to: String) -> Double? {
        guard let a = perUSD[from.uppercased()], let b = perUSD[to.uppercased()], a > 0, b > 0 else { return nil }
        return amount / a * b
    }

    public func isStale(now: Date = Date(), after hours: Double = 12) -> Bool { now.timeIntervalSince(date) > hours * 3600 }

    // MARK: reading what the service sends

    /// `{"result":"success","time_last_update_unix":1766275201,"rates":{"USD":1,"EUR":0.85,…}}`
    public static func parse(_ data: Data, now: Date = Date()) -> CurrencyRates? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (json["result"] as? String).map({ $0 == "success" }) ?? true,
              let raw = json["rates"] as? [String: Any] else { return nil }
        var rates: [String: Double] = [:]
        for (code, value) in raw {
            if let v = (value as? NSNumber)?.doubleValue, v.isFinite, v > 0 { rates[code.uppercased()] = v }
        }
        guard rates["USD"] != nil, rates.count >= 10 else { return nil }
        let stamp = (json["time_last_update_unix"] as? NSNumber)?.doubleValue
        return CurrencyRates(date: stamp.map { Date(timeIntervalSince1970: $0) } ?? now, perUSD: rates)
    }

    // MARK: kept between launches

    static let defaultsKey = "skydrive.currency.rates"

    public static func stored(in d: UserDefaults = .standard) -> CurrencyRates? {
        guard let data = d.data(forKey: defaultsKey) else { return nil }
        return try? JSONDecoder().decode(CurrencyRates.self, from: data)
    }

    public func store(in d: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { d.set(data, forKey: Self.defaultsKey) }
    }

    /// «курс на 21 декабря».
    public var dateNote: String {
        let f = DateFormatter()
        f.locale = Locale(identifier: "ru_RU")
        f.dateFormat = "d MMMM"
        return "курс на " + f.string(from: date)
    }
}
