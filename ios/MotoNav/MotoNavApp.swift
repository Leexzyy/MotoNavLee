import MapKit
import SwiftUI

@main
struct MotoNavApp: App {
    @StateObject private var navigation = Navigation()
    var body: some Scene {
        WindowGroup { Home(navigation: navigation, screen: navigation.screen) }
    }
}

private struct Home: View {
    @Environment(\.scenePhase) private var scenePhase
    @ObservedObject var navigation: Navigation
    @ObservedObject var screen: RoundScreen
    @AppStorage("screenBrightness") private var brightness = 160.0
    @State private var camera: MapCameraPosition = .automatic
    @State private var query = ""
    @State private var results: [MKMapItem] = []
    @State private var showingSearch = false
    @State private var showingScreen = false
    @State private var showingWeather = false
    @State private var searchError: String?
    @State private var searchTask: Task<Void, Never>?
    @State private var searching = false

    var body: some View {
        NavigationStack {
            Map(position: $camera) {
                UserAnnotation()
                if let route = navigation.route {
                    MapPolyline(route.polyline).stroke(.cyan, lineWidth: 6)
                }
                if let destination = navigation.destination {
                    Marker(destination.name ?? "目的地", coordinate: destination.placemark.coordinate)
                }
            }
            .mapControls { MapUserLocationButton(); MapCompass(); MapScaleView() }
            .safeAreaInset(edge: .bottom) { controls }
            .navigationTitle("MotoNav")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button { navigation.requestLocation(); showingWeather = true } label: { Label("天气", systemImage: "cloud.sun") }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Button { showingScreen = true } label: {
                        Label("圆屏", systemImage: screen.linkReady ? "checkmark.circle.fill" : "display")
                    }
                }
            }
            .sheet(isPresented: $showingSearch) { searchSheet }
            .sheet(isPresented: $showingScreen) { screenSheet }
            .sheet(isPresented: $showingWeather) { WeatherScreen(location: navigation.location, screen: screen) }
            .onChange(of: screen.linkReady) { _, ready in
                if ready {
                    screen.brightness(Int(brightness))
                    navigation.syncScreen()
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { navigation.suspendIdleLocation() }
                if phase == .active, navigation.location != nil { navigation.requestLocation() }
            }
            .onChange(of: navigation.route) { _, route in
                if let route, navigation.mode == .idle { camera = .rect(route.polyline.boundingMapRect) }
            }
        }
    }

    private var controls: some View {
        VStack(alignment: .leading, spacing: 12) {
            if let error = navigation.error {
                Text(error).font(.footnote).foregroundStyle(.orange)
            }
            if navigation.mode == .idle {
                if let route = navigation.route {
                    Text(navigation.destination?.name ?? "目的地").font(.headline)
                    Text("\(route.distance / 1000, specifier: "%.1f") 公里 · 约 \(Int((route.expectedTravelTime / 60).rounded())) 分钟")
                        .font(.subheadline).foregroundStyle(.secondary)
                } else {
                    Text(navigation.instruction.isEmpty ? "尚未开始导航" : navigation.instruction).font(.headline)
                }
                HStack {
                    Button {
                        navigation.requestLocation()
                        showingSearch = true
                    } label: { Label("搜索目的地", systemImage: "magnifyingglass") }
                    .buttonStyle(.borderedProminent)
                    if navigation.route != nil {
                        Button("开始导航") { start(.guidance) }.buttonStyle(.bordered)
                    } else {
                        Button("开始巡航") { start(.cruise) }.buttonStyle(.bordered)
                    }
                }
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(navigation.instruction).font(.title3.bold())
                    Spacer()
                    Text(navigation.speed.map { "\($0) km/h" } ?? "定位中").font(.subheadline.monospacedDigit())
                }
                if let next = navigation.nextDistance, let remaining = navigation.remaining {
                    Text("下一步 \(next) 米 · 剩余 \(Double(remaining) / 1000.0, specifier: "%.1f") 公里")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Button("结束", role: .destructive) { navigation.stop() }.buttonStyle(.bordered)
            }
            if navigation.planning { ProgressView("正在规划路线") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(.regularMaterial)
    }

    private func start(_ mode: Navigation.Mode) {
        navigation.requestLocation()
        navigation.start(mode)
        if navigation.mode != .idle { camera = .userLocation(followsHeading: true, fallback: .automatic) }
    }

    private var searchSheet: some View {
        NavigationStack {
            List {
                TextField("输入地点或地址", text: $query)
                    .submitLabel(.search).onSubmit(search)
                Button("搜索", action: search).disabled(query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                if searching { ProgressView() }
                if let searchError { Text(searchError).foregroundStyle(.secondary) }
                ForEach(Array(results.enumerated()), id: \.offset) { _, item in
                    Button {
                        showingSearch = false
                        Task { await navigation.plan(to: item) }
                    } label: {
                        VStack(alignment: .leading) {
                            Text(item.name ?? "未命名地点")
                            if let address = item.placemark.title {
                                Text(address).font(.caption).foregroundStyle(.secondary)
                            }
                        }
                    }
                }
            }
            .navigationTitle("搜索目的地")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { showingSearch = false } }
            .onDisappear { searchTask?.cancel(); searching = false }
        }
    }

    private func search() {
        let term = query.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !term.isEmpty else { return }
        searchTask?.cancel()
        searchError = nil
        searching = true
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = term
        if let fix = navigation.location {
            request.region = MKCoordinateRegion(center: fix.coordinate, latitudinalMeters: 40_000, longitudinalMeters: 40_000)
        }
        searchTask = Task {
            do {
                let items = try await MKLocalSearch(request: request).start().mapItems
                guard !Task.isCancelled else { return }
                results = items
                searchError = items.isEmpty ? "没有找到结果" : nil
            } catch {
                guard !Task.isCancelled else { return }
                searchError = "搜索失败，请检查网络后重试"
                results = []
            }
            searching = false
        }
    }

    private var themePage: some View {
        List {
            Section {
                themeRow(.dragonRadar, icon: "scope")
                themeRow(.arrows, icon: "arrow.turn.up.right")
            } header: {
                Text("路线与箭头")
            } footer: {
                Text("龙珠雷达在绿色网格上显示路线，可在没有底图时使用。")
            }
            Section {
                ForEach(Navigation.ScreenTheme.allCases.filter { $0.basemapStyle == .roads }) { theme in
                    themeRow(theme, icon: "map")
                }
                themeRow(.satellite, icon: "globe.americas")
            } header: {
                Text("地图主题")
            } footer: {
                Text("开始导航后，iPhone 会联网获取 Apple 地图并发送到圆屏。")
            }
            if let status = navigation.basemapStatus {
                Section { Text(status).foregroundStyle(.secondary) }
            }
        }
        .navigationTitle("圆屏主题")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func themeRow(_ theme: Navigation.ScreenTheme, icon: String) -> some View {
        let selected = navigation.screenTheme == theme
        return Button {
            navigation.screenTheme = theme
        } label: {
            HStack {
                Label(theme.title, systemImage: icon)
                Spacer()
                if selected {
                    Image(systemName: "checkmark").foregroundStyle(Color.accentColor)
                        .accessibilityHidden(true)
                }
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityAddTraits(selected ? .isSelected : [])
    }

    private var screenSheet: some View {
        NavigationStack {
            Form {
                Section("圆屏连接") {
                    Text(screen.status)
                    if let battery = screen.battery { LabeledContent("电量", value: "\(battery)%") }
                    if screen.connected {
                        Button("断开", role: .destructive) { screen.disconnect() }
                    } else {
                        Button("搜索附近圆屏") { screen.scan() }
                        ForEach(screen.devices, id: \.identifier) { device in
                            Button(device.name ?? "MotoNav 圆屏") { screen.connect(device) }
                        }
                    }
                }
                Section("圆屏主题") {
                    NavigationLink {
                        themePage
                    } label: {
                        LabeledContent("导航画面", value: navigation.screenTheme.title)
                    }
                }
                Section("设置") {
                    LabeledContent("圆屏亮度", value: "\(Int(brightness / 255 * 100))%")
                    Slider(value: $brightness, in: 5...255, step: 1)
                        .accessibilityLabel("圆屏亮度")
                        .onChange(of: brightness) { _, value in screen.brightness(Int(value)) }
                    Toggle("导航语音", isOn: $navigation.voiceEnabled)
                }
            }
            .navigationTitle("圆屏")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { showingScreen = false } }
        }
    }
}
