import Foundation

// MARK: - Data models

public struct WeatherForecast: Sendable, Equatable {
    public struct HourPoint: Sendable, Equatable {
        /// Hour of day (0...23) on `dayOffset` (0 = today, 1 = tomorrow, 2 = day after).
        public let dayOffset: Int
        public let hour: Int
        public let tempC: Double
        public let feelsLikeC: Double
        public let precipProb: Int       // 0...100
        public let precipMm: Double
        public let windMs: Double
        public let code: Int

        public init(dayOffset: Int, hour: Int, tempC: Double, feelsLikeC: Double, precipProb: Int, precipMm: Double, windMs: Double, code: Int) {
            self.dayOffset = dayOffset
            self.hour = hour
            self.tempC = tempC
            self.feelsLikeC = feelsLikeC
            self.precipProb = precipProb
            self.precipMm = precipMm
            self.windMs = windMs
            self.code = code
        }
    }

    public struct DayPoint: Sendable, Equatable {
        public let dayOffset: Int
        public let minC: Double
        public let maxC: Double
        public let precipProbMax: Int
        public let precipMmSum: Double
        public let windMaxMs: Double
        public let code: Int

        public init(dayOffset: Int, minC: Double, maxC: Double, precipProbMax: Int, precipMmSum: Double, windMaxMs: Double, code: Int) {
            self.dayOffset = dayOffset
            self.minC = minC
            self.maxC = maxC
            self.precipProbMax = precipProbMax
            self.precipMmSum = precipMmSum
            self.windMaxMs = windMaxMs
            self.code = code
        }
    }

    public let city: String
    public let currentTempC: Double
    public let currentFeelsLikeC: Double
    public let currentWindMs: Double
    public let currentCode: Int
    public let hours: [HourPoint]
    public let days: [DayPoint]
    public let fetchedAt: Date
    var localCalendar: Calendar {
        var calendar = Calendar.current
        if let id = WeatherLocation.known(city)?.tz, let zone = TimeZone(identifier: id) { calendar.timeZone = zone }
        return calendar
    }

    public init(
        city: String,
        currentTempC: Double,
        currentFeelsLikeC: Double,
        currentWindMs: Double,
        currentCode: Int,
        hours: [HourPoint],
        days: [DayPoint],
        fetchedAt: Date = Date()
    ) {
        self.city = city
        self.currentTempC = currentTempC
        self.currentFeelsLikeC = currentFeelsLikeC
        self.currentWindMs = currentWindMs
        self.currentCode = currentCode
        self.hours = hours
        self.days = days
        self.fetchedAt = fetchedAt
    }
}

public protocol WeatherFetching: Sendable {
    func fetch(city: String) async throws -> WeatherForecast
}

// MARK: - Known cities + timezone auto-detection

public enum WeatherLocation {
    public struct CityCoord: Sendable {
        public let display: String
        public let lat: Double
        public let lon: Double
        public let tz: String
        public let aliases: [String]
    }

    public static let knownCities: [CityCoord] = [
        CityCoord(display: "Алматы", lat: 43.2389, lon: 76.8897, tz: "Asia/Almaty", aliases: ["алматы", "алма-ата", "алма ата", "almaty"]),
        CityCoord(display: "Астана", lat: 51.1694, lon: 71.4491, tz: "Asia/Almaty", aliases: ["астана", "астане", "астану", "astana", "нур-султан"]),
        CityCoord(display: "Шымкент", lat: 42.3417, lon: 69.5901, tz: "Asia/Almaty", aliases: ["шымкент", "шымкенте", "чимкент", "shymkent"]),
        CityCoord(display: "Москва", lat: 55.7558, lon: 37.6173, tz: "Europe/Moscow", aliases: ["москва", "москве", "москвы", "москву", "moscow"]),
        CityCoord(display: "Санкт-Петербург", lat: 59.9343, lon: 30.3351, tz: "Europe/Moscow", aliases: ["санкт-петербург", "санкт петербург", "питер", "питере", "спб", "saint petersburg", "st petersburg"]),
        CityCoord(display: "Ташкент", lat: 41.2995, lon: 69.2401, tz: "Asia/Tashkent", aliases: ["ташкент", "ташкенте", "tashkent"]),
        CityCoord(display: "Бишкек", lat: 42.8746, lon: 74.5698, tz: "Asia/Bishkek", aliases: ["бишкек", "бишкеке", "bishkek"]),
        CityCoord(display: "Тбилиси", lat: 41.7151, lon: 44.8271, tz: "Asia/Tbilisi", aliases: ["тбилиси", "tbilisi"]),
        CityCoord(display: "Ереван", lat: 40.1792, lon: 44.4991, tz: "Asia/Yerevan", aliases: ["ереван", "ереване", "yerevan"]),
        CityCoord(display: "Баку", lat: 40.4093, lon: 49.8671, tz: "Asia/Baku", aliases: ["баку", "baku"]),
        CityCoord(display: "Киев", lat: 50.4501, lon: 30.5234, tz: "Europe/Kyiv", aliases: ["киев", "киеве", "kyiv", "kiev"]),
        CityCoord(display: "Минск", lat: 53.9006, lon: 27.5590, tz: "Europe/Minsk", aliases: ["минск", "минске", "minsk"]),
        CityCoord(display: "Лондон", lat: 51.5072, lon: -0.1276, tz: "Europe/London", aliases: ["лондон", "лондоне", "london"]),
        CityCoord(display: "Париж", lat: 48.8566, lon: 2.3522, tz: "Europe/Paris", aliases: ["париж", "париже", "paris"]),
        CityCoord(display: "Берлин", lat: 52.5200, lon: 13.4050, tz: "Europe/Berlin", aliases: ["берлин", "берлине", "berlin"]),
        CityCoord(display: "Мадрид", lat: 40.4168, lon: -3.7038, tz: "Europe/Madrid", aliases: ["мадрид", "мадриде", "madrid"]),
        CityCoord(display: "Стамбул", lat: 41.0082, lon: 28.9784, tz: "Europe/Istanbul", aliases: ["стамбул", "стамбуле", "istanbul"]),
        CityCoord(display: "Дубай", lat: 25.2048, lon: 55.2708, tz: "Asia/Dubai", aliases: ["дубай", "дубае", "dubai"]),
        CityCoord(display: "Нью-Йорк", lat: 40.7128, lon: -74.0060, tz: "America/New_York", aliases: ["нью-йорк", "нью-йорке", "нью йорк", "new york"]),
        CityCoord(display: "Лос-Анджелес", lat: 34.0522, lon: -118.2437, tz: "America/Los_Angeles", aliases: ["лос-анджелес", "лос-анджелесе", "лос анджелес", "los angeles"]),
        CityCoord(display: "Сан-Франциско", lat: 37.7749, lon: -122.4194, tz: "America/Los_Angeles", aliases: ["сан-франциско", "сан франциско", "san francisco"]),
        CityCoord(display: "Токио", lat: 35.6762, lon: 139.6503, tz: "Asia/Tokyo", aliases: ["токио", "tokyo"]),
        CityCoord(display: "Сеул", lat: 37.5665, lon: 126.9780, tz: "Asia/Seoul", aliases: ["сеул", "сеуле", "seoul"]),
        CityCoord(display: "Пекин", lat: 39.9042, lon: 116.4074, tz: "Asia/Shanghai", aliases: ["пекин", "пекине", "beijing"]),
        CityCoord(display: "Сингапур", lat: 1.3521, lon: 103.8198, tz: "Asia/Singapore", aliases: ["сингапур", "сингапуре", "singapore"]),
        CityCoord(display: "Сидней", lat: -33.8688, lon: 151.2093, tz: "Australia/Sydney", aliases: ["сидней", "сиднее", "sydney"]),
        CityCoord(display: "Дели", lat: 28.6139, lon: 77.2090, tz: "Asia/Kolkata", aliases: ["дели", "delhi"]),
    ]

    public static func known(_ query: String) -> CityCoord? {
        let norm = query.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "ё", with: "е")
        guard !norm.isEmpty else { return nil }
        return knownCities.first { c in
            c.display.lowercased().replacingOccurrences(of: "ё", with: "е") == norm
                || c.aliases.contains(norm)
        }
    }

    /// Resolves the default city privately: saved UserProfile homeCity → macOS system TimeZone city → fallback.
    public static func defaultCity(profile: UserProfile = UserProfileStore.shared.load(), timeZoneID: String = TimeZone.current.identifier) -> String {
        let saved = profile.homeCity.trimmingCharacters(in: .whitespacesAndNewlines)
        if profile.enabled, !saved.isEmpty { return saved }
        if let byTZ = knownCities.first(where: { $0.tz == timeZoneID }) {
            return byTZ.display
        }
        // Derive city name from IANA timezone identifier (e.g., "Europe/Warsaw" → "Warsaw").
        if let part = timeZoneID.split(separator: "/").last, !part.isEmpty {
            return part.replacingOccurrences(of: "_", with: " ")
        }
        return "Москва"
    }
}

// MARK: - Live Open-Meteo fetcher with 15-min cache

public final class OpenMeteoWeatherFetcher: WeatherFetching, Sendable {
    public static let shared = OpenMeteoWeatherFetcher()
    private let cache = Guarded<[String: WeatherForecast]>([:])
    private let ttl: TimeInterval = 15 * 60

    public init() {}

    public func fetch(city rawCity: String) async throws -> WeatherForecast {
        let key = rawCity.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().replacingOccurrences(of: "ё", with: "е")
        if let cached = cache.withLock({ $0[key] }), Date().timeIntervalSince(cached.fetchedAt) < ttl,
           cached.localCalendar.isDateInToday(cached.fetchedAt) {
            return cached
        }

        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }

        let display: String
        let lat: Double
        let lon: Double
        if let known = WeatherLocation.known(rawCity) {
            display = known.display
            lat = known.lat
            lon = known.lon
        } else {
            let geo = try await geocode(city: rawCity, session: session)
            display = geo.name
            lat = geo.lat
            lon = geo.lon
        }

        let urlStr = "https://api.open-meteo.com/v1/forecast?latitude=\(lat)&longitude=\(lon)&current=temperature_2m,apparent_temperature,weather_code,wind_speed_10m&hourly=temperature_2m,apparent_temperature,precipitation_probability,precipitation,weather_code,wind_speed_10m&daily=temperature_2m_max,temperature_2m_min,precipitation_probability_max,precipitation_sum,weather_code,wind_speed_10m_max&wind_speed_unit=ms&forecast_days=7&timezone=auto"
        guard let url = URL(string: urlStr) else { throw HandError.actionFailed("Некорректный адрес прогноза") }
        var req = URLRequest(url: url)
        req.timeoutInterval = 7
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw HandError.actionFailed("Сервис погоды временно не отвечает")
        }
        let forecast = try Self.parseForecast(data: data, city: display)
        cache.withLock { $0[key] = forecast }
        return forecast
    }

    private func makeSession() -> URLSession {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.urlCache = nil
        cfg.waitsForConnectivity = false
        return URLSession(configuration: cfg)
    }

    private func geocode(city: String, session: URLSession) async throws -> (name: String, lat: Double, lon: Double) {
        let encoded = CommandLibrary.percentEncode(city)
        guard let url = URL(string: "https://geocoding-api.open-meteo.com/v1/search?name=\(encoded)&count=1&language=ru&format=json") else {
            throw HandError.actionFailed("Не удалось найти город «\(city)»")
        }
        var req = URLRequest(url: url)
        req.timeoutInterval = 6
        let (data, resp) = try await session.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else {
            throw HandError.actionFailed("Не удалось определить координаты города «\(city)»")
        }
        struct GeoResp: Decodable {
            struct Item: Decodable { let name: String; let latitude: Double; let longitude: Double }
            let results: [Item]?
        }
        guard let hit = try? JSONDecoder().decode(GeoResp.self, from: data).results?.first else {
            throw HandError.actionFailed("Город «\(city)» не найден")
        }
        return (hit.name, hit.latitude, hit.longitude)
    }

    public static func parseForecast(data: Data, city: String, now: Date = Date()) throws -> WeatherForecast {
        struct Payload: Decodable {
            struct Current: Decodable {
                let temperature_2m: Double
                let apparent_temperature: Double?
                let weather_code: Int?
                let wind_speed_10m: Double?
            }
            struct Hourly: Decodable {
                let time: [String]
                let temperature_2m: [Double]
                let apparent_temperature: [Double]?
                let precipitation_probability: [Int]?
                let precipitation: [Double]?
                let weather_code: [Int]?
                let wind_speed_10m: [Double]?
            }
            struct Daily: Decodable {
                let time: [String]
                let temperature_2m_max: [Double]
                let temperature_2m_min: [Double]
                let precipitation_probability_max: [Int]?
                let precipitation_sum: [Double]?
                let weather_code: [Int]?
                let wind_speed_10m_max: [Double]?
            }
            let current: Current
            let hourly: Hourly
            let daily: Daily
        }
        guard let p = try? JSONDecoder().decode(Payload.self, from: data) else {
            throw HandError.actionFailed("Не удалось разобрать прогноз погоды")
        }

        let baseDate = p.daily.time.first ?? ""
        var dayIndex: [String: Int] = [:]
        for (i, d) in p.daily.time.enumerated() { dayIndex[d] = i }

        var hours: [WeatherForecast.HourPoint] = []
        let hCount = min(p.hourly.time.count, p.hourly.temperature_2m.count)
        for i in 0..<hCount {
            let stamp = p.hourly.time[i] // "2026-12-21T16:00"
            let parts = stamp.split(separator: "T")
            guard parts.count == 2 else { continue }
            let dayStr = String(parts[0])
            guard let offset = dayIndex[dayStr], offset < 7 else { continue }
            let hour = Int(parts[1].prefix(2)) ?? 0
            hours.append(.init(
                dayOffset: offset,
                hour: hour,
                tempC: p.hourly.temperature_2m[i],
                feelsLikeC: p.hourly.apparent_temperature?[safe: i] ?? p.hourly.temperature_2m[i],
                precipProb: p.hourly.precipitation_probability?[safe: i] ?? 0,
                precipMm: p.hourly.precipitation?[safe: i] ?? 0,
                windMs: p.hourly.wind_speed_10m?[safe: i] ?? 0,
                code: p.hourly.weather_code?[safe: i] ?? 0
            ))
        }
        _ = baseDate

        var days: [WeatherForecast.DayPoint] = []
        let dCount = min(p.daily.time.count, min(p.daily.temperature_2m_min.count, p.daily.temperature_2m_max.count))
        for i in 0..<dCount {
            days.append(.init(
                dayOffset: i,
                minC: p.daily.temperature_2m_min[i],
                maxC: p.daily.temperature_2m_max[i],
                precipProbMax: p.daily.precipitation_probability_max?[safe: i] ?? 0,
                precipMmSum: p.daily.precipitation_sum?[safe: i] ?? 0,
                windMaxMs: p.daily.wind_speed_10m_max?[safe: i] ?? 0,
                code: p.daily.weather_code?[safe: i] ?? 0
            ))
        }

        return WeatherForecast(
            city: city,
            currentTempC: p.current.temperature_2m,
            currentFeelsLikeC: p.current.apparent_temperature ?? p.current.temperature_2m,
            currentWindMs: p.current.wind_speed_10m ?? 0,
            currentCode: p.current.weather_code ?? 0,
            hours: hours,
            days: days,
            fetchedAt: now
        )
    }
}

// MARK: - Natural Russian Weather Analyzer

public enum WeatherAnalyzer {
    public struct Query: Sendable {
        public var day: String        // today | tomorrow | day_after | week
        public var part: String       // now | morning | day | evening | night | all
        public var focus: String      // summary | rain | umbrella | cold | clothes | wind
        public var currentHour: Int

        public init(day: String = "today", part: String = "now", focus: String = "summary", currentHour: Int = Calendar.current.component(.hour, from: Date())) {
            self.day = day
            self.part = part
            self.focus = focus
            self.currentHour = currentHour
        }
    }

    public static func answer(_ f: WeatherForecast, query q: Query) -> String {
        if q.day == "week" || q.day == "weekend" {
            let weekday = f.localCalendar.component(.weekday, from: f.fetchedAt)
            let lines = f.days.prefix(7).filter { d in
                q.day == "week" || (weekday == 1 ? d.dayOffset == 0 : [0, 6].contains((weekday - 1 + d.dayOffset) % 7))
            }.map { d -> String in
                let idx = d.dayOffset
                let label = idx == 0 ? "сегодня" : (idx == 1 ? "завтра" : (idx == 2 ? "послезавтра" : "через \(idx) дн."))
                return "\(label): \(fmtTemp(d.minC))…\(fmtTemp(d.maxC)) (\(condition(d.code)))"
            }
            return "\(f.city) на ближайшие дни: " + lines.joined(separator: "; ") + "."
        }

        let offset = SpokenDay.offset(q.day, now: f.fetchedAt, calendar: f.localCalendar)
        let dayHours = f.hours.filter { $0.dayOffset == offset }
        let targetHours = filterHours(dayHours, part: q.part, dayOffset: offset, currentHour: q.currentHour)
        let daySummary = f.days.first { $0.dayOffset == offset }

        let dayLabel = SpokenDay.label(q.day)
        let partLabel: String = {
            switch q.part {
            case "morning": return "утром"
            case "day": return "днём"
            case "evening": return "вечером"
            case "night": return "ночью"
            default: return offset == 0 ? "сейчас" : ""
            }
        }()

        // 1. Umbrella / rain focus
        if q.focus == "umbrella" || q.focus == "rain" {
            let checkHours = q.part == "now" || q.part == "all"
                ? (offset == 0 ? dayHours.filter { $0.hour >= max(0, q.currentHour) } : dayHours)
                : targetHours
            let wet = checkHours.filter { isPrecip($0) }
            if let firstWet = wet.first {
                let maxProb = wet.map(\.precipProb).max() ?? firstWet.precipProb
                let kind = isSnow(firstWet.code) ? "снег" : "дождь"
                let when = partLabel.isEmpty || partLabel == "сейчас" ? "около \(firstWet.hour):00" : "\(partLabel) (около \(firstWet.hour):00)"
                let advice = q.focus == "umbrella" ? " Лучше возьми зонт." : ""
                let probNote = maxProb >= 30 ? " (\(maxProb)%)" : ""
                return "\(f.city): \(dayLabel.lowercased()) \(when) ожидается \(kind)\(probNote).\(advice)"
            }
            if checkHours.isEmpty, let d = daySummary, d.precipProbMax >= 50 || d.precipMmSum >= 0.8 {
                let kind = isSnow(d.code) ? "снег" : "дождь"
                let advice = q.focus == "umbrella" ? " Зонт лучше взять." : ""
                return "\(f.city): \(dayLabel.lowercased()) возможен \(kind) (вероятность \(d.precipProbMax)%).\(advice)"
            }
            let scope = partLabel.isEmpty || partLabel == "сейчас" ? dayLabel.lowercased() : "\(dayLabel.lowercased()) \(partLabel)"
            let tail = q.focus == "umbrella" ? " — зонт не нужен." : "."
            return "\(f.city): \(scope) без осадков\(tail)"
        }

        // 2. Cold / clothes / wind focus
        if q.focus == "cold" || q.focus == "clothes" || q.focus == "wind" {
            let temp: Double
            let feels: Double
            let wind: Double
            let wet: Bool
            if offset == 0 && (q.part == "now" || q.part == "all") {
                temp = f.currentTempC
                feels = f.currentFeelsLikeC
                wind = f.currentWindMs
                wet = dayHours.filter { $0.hour >= q.currentHour }.contains(where: isPrecip)
            } else if !targetHours.isEmpty {
                temp = targetHours.map(\.tempC).min() ?? f.currentTempC
                feels = targetHours.map(\.feelsLikeC).min() ?? temp
                wind = targetHours.map(\.windMs).max() ?? f.currentWindMs
                wet = targetHours.contains(where: isPrecip)
            } else {
                temp = daySummary?.minC ?? f.currentTempC
                feels = temp
                wind = daySummary?.windMaxMs ?? f.currentWindMs
                wet = (daySummary?.precipProbMax ?? 0) >= 50
            }
            let scope = partLabel.isEmpty ? dayLabel.lowercased() : (offset == 0 && partLabel == "сейчас" ? "сейчас" : "\(dayLabel.lowercased()) \(partLabel)")
            let windNote = wind >= 6 ? ", ветер \(Int(wind.rounded())) м/с" : ""
            let feelsNote = abs(feels - temp) >= 3 ? " (ощущается \(fmtTemp(feels)))" : ""
            let advice = clothingAdvice(feelsLikeC: feels, windMs: wind, wet: wet)
            return "\(f.city): \(scope) \(fmtTemp(temp))\(feelsNote)\(windNote). \(advice)"
        }

        // 3. General summary
        if offset == 0 && (q.part == "now" || q.part == "all") {
            let feelsNote = abs(f.currentFeelsLikeC - f.currentTempC) >= 3 ? " (ощущается \(fmtTemp(f.currentFeelsLikeC)))" : ""
            var parts: [String] = ["\(f.city): сейчас \(fmtTemp(f.currentTempC))\(feelsNote), \(condition(f.currentCode))"]
            if let d = daySummary {
                parts.append("днём до \(fmtTemp(d.maxC))")
            }
            let upcomingWet = dayHours.filter { $0.hour >= q.currentHour && isPrecip($0) }
            if let firstWet = upcomingWet.first {
                let kind = isSnow(firstWet.code) ? "снег" : "дождь"
                let tip = isSnow(firstWet.code) ? "" : " Если собираешься выходить, лучше возьми зонт."
                return parts.joined(separator: ", ") + ". После \(firstWet.hour):00 ожидается \(kind).\(tip)"
            }
            if f.currentFeelsLikeC <= 5 {
                return parts.joined(separator: ", ") + ". На улице прохладно, одевайся теплее."
            }
            return parts.joined(separator: ", ") + ", без осадков."
        }

        // Tomorrow / day_after / specific part of day
        if !targetHours.isEmpty && q.part != "all" {
            let lo = targetHours.map(\.tempC).min() ?? f.currentTempC
            let hi = targetHours.map(\.tempC).max() ?? f.currentTempC
            let range = Int(lo.rounded()) == Int(hi.rounded()) ? fmtTemp(lo) : "\(fmtTemp(lo))…\(fmtTemp(hi))"
            let wet = targetHours.contains(where: isPrecip)
            let cond = wet ? "ожидаются осадки" : condition(targetHours[targetHours.count / 2].code)
            let wind = targetHours.map(\.windMs).max() ?? 0
            let windNote = wind >= 6 ? ", ветер \(Int(wind.rounded())) м/с" : ""
            return "\(dayLabel) \(partLabel) в \(f.city): \(range), \(cond)\(windNote)."
        }

        if let d = daySummary {
            let precip = (d.precipProbMax >= 50 || d.precipMmSum >= 0.8) ? ", возможны осадки (\(d.precipProbMax)%)" : ", без осадков"
            return "\(dayLabel) в \(f.city): от \(fmtTemp(d.minC)) до \(fmtTemp(d.maxC)), \(condition(d.code))\(precip)."
        }

        return "\(f.city): сейчас \(fmtTemp(f.currentTempC)), \(condition(f.currentCode))."
    }

    /// Detailed plain-text data block for `ModelAgent` when called via `get_weather`.
    public static func modelDetail(_ f: WeatherForecast) -> String {
        var lines: [String] = []
        lines.append("Город: \(f.city)")
        lines.append("Сейчас: \(fmtTemp(f.currentTempC)) (ощущается \(fmtTemp(f.currentFeelsLikeC))), ветер \(Int(f.currentWindMs.rounded())) м/с, \(condition(f.currentCode))")
        for d in f.days.prefix(4) {
            let label = d.dayOffset == 0 ? "Сегодня" : (d.dayOffset == 1 ? "Завтра" : (d.dayOffset == 2 ? "Послезавтра" : "День +\(d.dayOffset)"))
            lines.append("\(label): \(fmtTemp(d.minC))…\(fmtTemp(d.maxC)), \(condition(d.code)), осадки \(d.precipProbMax)% (\(String(format: "%.1f", d.precipMmSum)) мм), ветер до \(Int(d.windMaxMs.rounded())) м/с")
        }
        let todaySlots = [9, 13, 17, 20, 23].compactMap { h in f.hours.first { $0.dayOffset == 0 && $0.hour == h } }
        if !todaySlots.isEmpty {
            let row = todaySlots.map { "\($0.hour):00 \(fmtTemp($0.tempC)) (осадк \($0.precipProb)%)" }.joined(separator: ", ")
            lines.append("Сегодня по часам: \(row)")
        }
        return lines.joined(separator: "\n")
    }

    private static func filterHours(_ hours: [WeatherForecast.HourPoint], part: String, dayOffset: Int, currentHour: Int) -> [WeatherForecast.HourPoint] {
        switch part {
        case "morning": return hours.filter { (6...11).contains($0.hour) }
        case "day": return hours.filter { (12...17).contains($0.hour) }
        case "evening": return hours.filter { (18...22).contains($0.hour) }
        case "night": return hours.filter { $0.hour >= 22 || $0.hour <= 5 }
        case "now": return dayOffset == 0 ? hours.filter { $0.hour >= currentHour && $0.hour <= currentHour + 3 } : hours
        default: return hours
        }
    }

    private static func isPrecip(_ h: WeatherForecast.HourPoint) -> Bool {
        h.precipProb >= 45 || h.precipMm >= 0.3 || (51...99).contains(h.code)
    }

    private static func isSnow(_ code: Int) -> Bool {
        (71...77).contains(code) || code == 85 || code == 86
    }

    private static func clothingAdvice(feelsLikeC: Double, windMs: Double, wet: Bool) -> String {
        var base: String
        switch feelsLikeC {
        case ..<(-5): base = "Холодно — нужен пуховик или зимняя куртка и шапка."
        case -5..<5: base = "Холодно — лучше надеть тёплую куртку или пальто."
        case 5..<13: base = "Прохладно — лучше взять куртку или ветровку."
        case 13..<19: base = "Свежо — подойдёт кофта или лёгкая куртка."
        case 19..<26: base = "Тепло и комфортно — куртка не нужна."
        default: base = "Жарко — одевайся максимально легко."
        }
        if wet { base += " И прихвати зонт." }
        else if windMs >= 8 && feelsLikeC < 18 { base += " Из-за ветра ощущается холоднее." }
        return base
    }

    static func fmtTemp(_ c: Double) -> String {
        let r = Int(c.rounded())
        return r > 0 ? "+\(r)°" : "\(r)°"
    }

    static func condition(_ code: Int) -> String {
        switch code {
        case 0: return "ясно"
        case 1, 2: return "малооблачно"
        case 3: return "пасмурно"
        case 45, 48: return "туман"
        case 51...57: return "морось"
        case 61...67: return "дождь"
        case 71...77: return "снег"
        case 80...82: return "ливень"
        case 85, 86: return "снегопад"
        case 95...99: return "гроза"
        default: return "переменная облачность"
        }
    }
}

// MARK: - WeatherOps handler

struct WeatherOps: OperationHandler {
    let ops = ["weather.get", "weather.open"]
    let fetcher: any WeatherFetching
    let profileStore: UserProfileStore

    init(fetcher: any WeatherFetching = OpenMeteoWeatherFetcher.shared, profileStore: UserProfileStore = .shared) {
        self.fetcher = fetcher
        self.profileStore = profileStore
    }

    func tier(of op: OpCall) -> HandTier { .urlAndWorkspace }

    func perform(_ op: OpCall, context ctx: ExecContext) async throws -> HandActionResult {
        try Task.checkCancellation()
        ctx.markFirst()
        let explicitCity = (op.args["city"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let city = explicitCity.isEmpty ? WeatherLocation.defaultCity(profile: profileStore.load()) : explicitCity

        if op.name == "weather.open" {
            let query = CommandLibrary.percentEncode(explicitCity.isEmpty ? "погода" : "погода \(explicitCity)")
            guard let url = URL(string: "https://www.google.com/search?q=\(query)") else {
                throw HandError.invalidURL(query)
            }
            let r = try await ctx.hands.url.openURL(url, inApp: nil, activates: true, onFirstAction: nil)
            return HandActionResult(tier: .urlAndWorkspace, summary: "Погода: \(city)", visibleConfirmed: r.visibleConfirmed, visualEvidence: r.visualEvidence)
        }

        let forecast = try await fetcher.fetch(city: city)
        let query = WeatherAnalyzer.Query(
            day: (op.args["day"] ?? "today").lowercased(),
            part: (op.args["part"] ?? "now").lowercased(),
            focus: (op.args["focus"] ?? "summary").lowercased(),
            currentHour: forecast.localCalendar.component(.hour, from: Date())
        )
        let reply = WeatherAnalyzer.answer(forecast, query: query)
        let detail = WeatherAnalyzer.modelDetail(forecast)
        var res = HandActionResult(tier: .urlAndWorkspace, summary: reply, detail: detail, reply: reply)
        res.keepNote = true
        res.weatherCity = forecast.city
        return res
    }
}

private extension Array {
    subscript(safe index: Int) -> Element? {
        indices.contains(index) ? self[index] : nil
    }
}
