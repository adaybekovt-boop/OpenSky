import Foundation

/// The one request this feature makes: the public daily rates (no key, nothing about the person is sent).
public enum CurrencyRatesFetch {
    static let endpoint = "https://open.er-api.com/v6/latest/USD"

    /// Fetches the rates and keeps them; nil when there is no network or the answer is not rates.
    @discardableResult
    public static func refresh(session: URLSession? = nil, defaults: UserDefaults = .standard) async -> CurrencyRates? {
        guard let url = URL(string: endpoint) else { return nil }
        var req = URLRequest(url: url)
        req.timeoutInterval = 8
        let own: URLSession
        let owns: Bool
        if let session { own = session; owns = false } else {
            let c = URLSessionConfiguration.ephemeral
            c.urlCache = nil
            c.waitsForConnectivity = false
            own = URLSession(configuration: c)
            owns = true
        }
        defer { if owns { own.finishTasksAndInvalidate() } }
        guard let (data, response) = try? await own.data(for: req), (response as? HTTPURLResponse)?.statusCode == 200,
              let rates = CurrencyRates.parse(data) else { return nil }
        rates.store(in: defaults)
        return rates
    }

    /// In the background: only when the saved rates are older than half a day.
    public static func refreshIfStale(defaults: UserDefaults = .standard) async {
        if let saved = CurrencyRates.stored(in: defaults), !saved.isStale() { return }
        await refresh(defaults: defaults)
    }
}
