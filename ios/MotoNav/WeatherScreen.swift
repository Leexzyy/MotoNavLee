import CoreLocation
import Security
import SwiftUI

struct WeatherScreen: View {
    @Environment(\.dismiss) private var dismiss
    let location: CLLocation?
    @ObservedObject var screen: RoundScreen
    @AppStorage("weatherHost") private var savedHost = ""
    @State private var host = ""
    @State private var key = ""
    @State private var report: WeatherReport?
    @State private var failure: String?
    @State private var loading = false

    var body: some View {
        NavigationStack {
            Form {
                Section("和风天气") {
                    TextField("API Host", text: $host).keyboardType(.URL)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    SecureField("API Key", text: $key)
                        .textInputAutocapitalization(.never).autocorrectionDisabled()
                    Button("查询当前位置天气") { Task { await refresh() } }.disabled(loading)
                    if loading { ProgressView() }
                    if let failure { Text(failure).foregroundStyle(.secondary) }
                }
                if let report {
                    Section("实况") {
                        LabeledContent("天气", value: report.condition)
                        LabeledContent("温度", value: "\(report.temperature) °C")
                        if let humidity = report.humidity { LabeledContent("湿度", value: "\(humidity)%") }
                        if screen.linkReady {
                            Button("发送到圆屏") {
                                let calendar = Calendar.current
                                let now = Date()
                                let time = calendar.component(.hour, from: now) * 100 + calendar.component(.minute, from: now)
                                screen.send("#W,\(report.icon),\(report.temperature),\(time),H,0", key: "weather")
                            }
                        }
                        Link("数据来源 · 和风天气", destination: URL(string: "https://www.qweather.com/")!)
                    }
                }
            }
            .navigationTitle("天气")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .onAppear { host = savedHost; key = WeatherCredential.read() }
        }
    }

    private func refresh() async {
        failure = nil
        let domain = host.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            .replacingOccurrences(of: "^https://|/$", with: "", options: .regularExpression)
        let token = key.trimmingCharacters(in: .whitespacesAndNewlines)
        guard domain.range(of: #"^[a-z0-9](?:[a-z0-9-]*\.)+[a-z]{2,}$"#, options: .regularExpression) != nil,
              !token.isEmpty else {
            failure = "请输入和风天气 API Host 和 Key"
            return
        }
        guard let location, abs(location.timestamp.timeIntervalSinceNow) < 120 else {
            failure = "正在等待当前位置，请稍后重试"
            return
        }
        loading = true
        defer { loading = false }
        let coordinate = location.coordinate
        let point = String(format: "%.2f/%.2f", locale: Locale(identifier: "en_US_POSIX"), coordinate.latitude, coordinate.longitude)
        guard let url = URL(string: "https://\(domain)/weather/v1/current/\(point)?lang=zh&localTime=true") else { return }
        var request = URLRequest(url: url, timeoutInterval: 12)
        request.setValue(token, forHTTPHeaderField: "X-QW-Api-Key")

        do {
            let session = URLSession(configuration: .ephemeral, delegate: NoRedirect(), delegateQueue: nil)
            defer { session.finishTasksAndInvalidate() }
            let (data, response) = try await session.data(for: request)
            guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                failure = "和风天气请求失败，请检查 Host、Key 和服务权限"
                return
            }
            let decoded = try JSONDecoder().decode(WeatherReport.Response.self, from: data)
            guard (-100...70).contains(decoded.temperature.value) else { throw URLError(.cannotParseResponse) }
            report = WeatherReport(condition: decoded.condition.text,
                                   temperature: Int(decoded.temperature.value.rounded()),
                                   humidity: decoded.humidity.flatMap { (0...100).contains($0) ? Int($0.rounded()) : nil })
            savedHost = domain
            if !WeatherCredential.save(token) { failure = "天气已更新，Key 未能存入钥匙串" }
        } catch {
            failure = "无法获取天气，请检查网络或稍后重试"
        }
    }
}

private struct WeatherReport {
    struct Response: Decodable {
        struct Condition: Decodable { let text: String }
        struct Temperature: Decodable { let value: Double }
        let condition: Condition
        let temperature: Temperature
        let humidity: Double?
    }

    let condition: String
    let temperature: Int
    let humidity: Int?

    var icon: Int {
        if condition.contains("雷") { return 5 }
        if condition.contains("雪") { return 6 }
        if condition.contains("暴雨") || condition.contains("大雨") { return 4 }
        if condition.contains("雨") { return 3 }
        if condition.contains("雾") || condition.contains("霾") { return 7 }
        if condition.contains("云") { return 1 }
        return condition.contains("晴") ? 0 : 2
    }
}

private final class NoRedirect: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

private enum WeatherCredential {
    private static let account: [String: Any] = [
        kSecClass as String: kSecClassGenericPassword,
        kSecAttrService as String: "MotoNav.Weather",
        kSecAttrAccount as String: "qweather"
    ]

    static func read() -> String {
        var query = account
        query[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(query as CFDictionary, &value) == errSecSuccess,
              let data = value as? Data else { return "" }
        return String(decoding: data, as: UTF8.self)
    }

    static func save(_ key: String) -> Bool {
        let data = Data(key.utf8)
        let status = SecItemUpdate(account as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecSuccess { return true }
        guard status == errSecItemNotFound else { return false }
        var item = account
        item[kSecValueData as String] = data
        item[kSecAttrAccessible as String] = kSecAttrAccessibleWhenUnlockedThisDeviceOnly
        return SecItemAdd(item as CFDictionary, nil) == errSecSuccess
    }
}
