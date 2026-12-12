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
    @State private var camera: MapCameraPosition = .userLocation(fallback: .automatic)
    @State private var followsLocation = true
    @State private var nativeCameraCenter: CLLocationCoordinate2D?
    @State private var awaitingNativeCenter = true
    @State private var showingSearch = false
    @State private var showingScreen = false
    @State private var showingWeather = false

    var body: some View {
        NavigationStack {
            Map(position: $camera) {
                UserAnnotation()
                if let route = navigation.route {
                    MapPolyline(route.polyline).stroke(navigation.screenTheme.previewColors.route, lineWidth: 6)
                }
                if let destination = navigation.destination {
                    Marker(destination.name ?? "目的地", coordinate: destination.placemark.coordinate)
                }
            }
            .onMapCameraChange(frequency: .continuous) { context in
                guard followsLocation, awaitingNativeCenter, !camera.positionedByUser else { return }
                nativeCameraCenter = context.camera.centerCoordinate
                updateFollowCamera()
            }
            .mapStyle(navigation.screenTheme == .satellite ? .imagery : .standard)
            .mapControls { MapCompass(); MapScaleView() }
            .overlay(alignment: .topLeading) {
                Button(action: locateOnMap) {
                    Image(systemName: "location.fill")
                        .frame(width: 44, height: 44)
                }
                .buttonStyle(.plain)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12))
                .accessibilityLabel("回到当前位置")
                .padding()
            }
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
            .sheet(isPresented: $showingSearch) {
                DestinationSearchSheet(location: navigation.location) { destination in
                    showingSearch = false
                    Task { await navigation.plan(to: destination) }
                }
            }
            .sheet(isPresented: $showingScreen) { screenSheet }
            .sheet(isPresented: $showingWeather) { WeatherScreen(location: navigation.location, screen: screen) }
            .onChange(of: screen.linkReady) { _, ready in
                if ready {
                    screen.brightness(Int(brightness))
                    navigation.syncScreen()
                }
            }
            .onAppear { navigation.resumeLocationUpdates() }
            .onChange(of: scenePhase) { _, phase in
                if phase == .background { navigation.suspendIdleLocation() }
                if phase == .active { navigation.resumeLocationUpdates() }
            }
            .onChange(of: camera.positionedByUser) { _, movedByUser in
                if movedByUser { followsLocation = false }
            }
            .onChange(of: navigation.location) { _, _ in updateFollowCamera() }
            .onChange(of: navigation.phoneHeading) { _, _ in updateFollowCamera() }
            .onChange(of: navigation.mode) { _, mode in
                if mode != .idle { recenterMap() }
            }
            .onChange(of: navigation.route) { _, route in
                if let route, navigation.mode == .idle {
                    followsLocation = false
                    camera = .rect(route.polyline.boundingMapRect)
                }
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
                .disabled(navigation.waitingForLocation)
            } else {
                HStack(alignment: .firstTextBaseline) {
                    Text(navigation.instruction).font(.title3.bold())
                    Spacer()
                    TimelineView(.periodic(from: .now, by: 5)) { context in
                        navigationLocationStatus(at: context.date)
                    }
                }
                if let next = navigation.nextDistance, let remaining = navigation.remaining {
                    Text("下一步 \(next) 米 · 剩余 \(Double(remaining) / 1000.0, specifier: "%.1f") 公里")
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                Button("结束", role: .destructive) { navigation.stop() }.buttonStyle(.bordered)
            }
            if navigation.waitingForLocation {
                HStack {
                    ProgressView("正在获取位置")
                    Spacer()
                    Button("取消") { navigation.cancelLocationWait() }
                }
            }
            if navigation.planning { ProgressView("正在规划路线") }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(20)
        .background(.regularMaterial)
    }

    private func locateOnMap() {
        navigation.requestLocation()
        recenterMap()
    }

    private func recenterMap() {
        followsLocation = true
        if navigation.nativeMapUsesGCJ02 != nil {
            updateFollowCamera()
        } else {
            awaitingNativeCenter = true
            nativeCameraCenter = nil
            camera = .userLocation(followsHeading: false, fallback: .automatic)
        }
    }

    private func updateFollowCamera() {
        guard followsLocation, let fix = navigation.location, Navigation.hasRecentLocation(fix) else { return }
        if awaitingNativeCenter {
            guard let nativeCameraCenter, navigation.alignWithNativeMap(center: nativeCameraCenter) else { return }
            awaitingNativeCenter = false
        }
        camera = .camera(MapCamera(centerCoordinate: navigation.mapCoordinate(for: fix),
                                   distance: 450,
                                   heading: Double(navigation.phoneHeading ?? 0)))
    }

    @ViewBuilder
    private func navigationLocationStatus(at date: Date) -> some View {
        if let fix = navigation.location, Navigation.hasRecentLocation(fix, at: date) {
            VStack(alignment: .trailing, spacing: 2) {
                if fix.horizontalAccuracy > Navigation.navigationAccuracy {
                    Text("定位精度较低")
                } else {
                    Text(navigation.speed.map { "\($0) km/h" } ?? "车速暂不可用")
                }
                Text("估计误差约 \(fix.horizontalAccuracy, specifier: "%.0f") 米")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .font(.subheadline.monospacedDigit())
        } else {
            Text("等待位置更新").font(.subheadline).foregroundStyle(.secondary)
        }
    }

    private func start(_ mode: Navigation.Mode) {
        navigation.requestLocation()
        navigation.start(mode)
    }

    private var themePage: some View {
        List {
            Section("当前主题预览") {
                let theme = navigation.screenTheme
                let colors = theme.previewColors
                HStack(spacing: 16) {
                    ZStack {
                        Circle().fill(colors.background)
                        if theme == .arrows {
                            Image(systemName: "arrow.turn.up.right")
                                .font(.system(size: 28, weight: .bold))
                                .foregroundStyle(colors.route)
                        } else {
                            Canvas { context, size in
                                let width = size.width
                                let height = size.height
                                let roads = Path { path in
                                    for fraction in [0.3, 0.65] {
                                        path.move(to: CGPoint(x: width * fraction, y: 0))
                                        path.addLine(to: CGPoint(x: width * fraction, y: height))
                                        path.move(to: CGPoint(x: 0, y: height * fraction))
                                        path.addLine(to: CGPoint(x: width, y: height * fraction))
                                    }
                                }
                                let route = Path { path in
                                    path.move(to: CGPoint(x: width * 0.3, y: height * 0.82))
                                    path.addLine(to: CGPoint(x: width * 0.3, y: height * 0.52))
                                    path.addLine(to: CGPoint(x: width * 0.65, y: height * 0.52))
                                    path.addLine(to: CGPoint(x: width * 0.65, y: height * 0.24))
                                }
                                context.stroke(roads, with: .color(colors.road), lineWidth: 2)
                                context.stroke(route, with: .color(colors.route), style: StrokeStyle(lineWidth: 4, lineCap: .round, lineJoin: .round))
                            }
                        }
                    }
                    .frame(width: 68, height: 68)
                    .clipShape(Circle())
                    .accessibilityHidden(true)

                    VStack(alignment: .leading, spacing: 4) {
                        Text(theme.title).font(.headline)
                        if !screen.linkReady {
                            Text("连接圆屏后同步")
                        } else if navigation.mode == .idle {
                            Text("开始巡航或导航后显示")
                        } else if let status = navigation.basemapStatus ?? screen.basemapDelivery {
                            Text(status)
                        }
                    }
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
                }
            }
            Section {
                themeRow(.dragonRadar, icon: "scope")
                themeRow(.radar, icon: "dot.radiowaves.left.and.right")
                ForEach(Navigation.ScreenTheme.allCases.filter { $0.basemapStyle == .roads && $0 != .radar }) { theme in
                    themeRow(theme, icon: "map")
                }
                themeRow(.satellite, icon: "globe.americas")
            } header: {
                Text("地图主题")
            } footer: {
                Text("龙珠雷达可直接显示路线。巡航或导航时，其他主题会联网获取 Apple 地图底图。")
            }
            Section("显示模式") {
                themeRow(.arrows, icon: "arrow.turn.up.right")
            }
        }
        .navigationTitle("圆屏主题")
        .navigationBarTitleDisplayMode(.inline)
    }

    private func themeRow(_ theme: Navigation.ScreenTheme, icon: String) -> some View {
        let selected = navigation.screenTheme == theme
        return Button {
            navigation.selectScreenTheme(theme)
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
                    if screen.connected, !screen.linkReady {
                        Text("仅在 iPhone 弹出系统配对窗口时输入圆屏上的配对码。")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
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

private struct DestinationSearchSheet: View {
    @Environment(\.dismiss) private var dismiss
    @FocusState private var searchFocused: Bool
    @State private var query = ""
    @StateObject private var search = DestinationSearch()
    let location: CLLocation?
    let onSelect: (MKMapItem) -> Void

    private var term: String { query.trimmingCharacters(in: .whitespacesAndNewlines) }

    var body: some View {
        NavigationStack {
            List {
                HStack {
                    TextField("输入地点或地址", text: $query)
                        .focused($searchFocused)
                        .submitLabel(.search)
                        .autocorrectionDisabled()
                        .onSubmit(submit)
                    if !query.isEmpty {
                        Button {
                            query = ""
                            searchFocused = true
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.borderless)
                        .accessibilityLabel("清除搜索")
                    }
                }

                if let status = search.status {
                    Text(status).foregroundStyle(.secondary)
                }

                ForEach(search.suggestions, id: \.self) { suggestion in
                    Button {
                        searchFocused = false
                        let request = MKLocalSearch.Request(completion: suggestion)
                        search.run(request, near: location, onSelect: onSelect)
                    } label: {
                        destinationRow(suggestion.title, subtitle: suggestion.subtitle)
                    }
                }

                ForEach(Array(search.results.enumerated()), id: \.offset) { _, item in
                    Button {
                        onSelect(item)
                    } label: {
                        destinationRow(item.name ?? "未命名地点", subtitle: item.placemark.title ?? "")
                    }
                }

                if !term.isEmpty && !search.searching && search.results.isEmpty {
                    Button(action: submit) {
                        Label("搜索「\(term)」", systemImage: "magnifyingglass")
                    }
                }
            }
            .listStyle(.insetGrouped)
            .scrollDismissesKeyboard(.interactively)
            .navigationTitle("搜索目的地")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("完成") { dismiss() } }
            .onAppear { searchFocused = true }
            .onChange(of: term) { _, newTerm in
                search.suggest(newTerm, near: location)
            }
            .onDisappear { search.cancel() }
        }
    }

    private func submit() {
        guard !term.isEmpty else { return }
        searchFocused = false
        let request = MKLocalSearch.Request()
        request.naturalLanguageQuery = term
        search.run(request, near: location)
    }

    private func destinationRow(_ title: String, subtitle: String) -> some View {
        Label {
            VStack(alignment: .leading, spacing: 4) {
                Text(title)
                if !subtitle.isEmpty && subtitle != title {
                    Text(subtitle).font(.subheadline).foregroundStyle(.secondary)
                }
            }
        } icon: {
            Image(systemName: "mappin.circle")
                .foregroundStyle(Color.accentColor)
        }
        .frame(minHeight: 44, alignment: .leading)
    }
}

@MainActor
private final class DestinationSearch: NSObject, ObservableObject, @preconcurrency MKLocalSearchCompleterDelegate {
    @Published private(set) var suggestions: [MKLocalSearchCompletion] = []
    @Published private(set) var results: [MKMapItem] = []
    @Published private(set) var status: String?
    @Published private(set) var searching = false

    private var completionTask: Task<Void, Never>?
    private var completer: MKLocalSearchCompleter?
    private var search: MKLocalSearch?

    func suggest(_ term: String, near location: CLLocation?) {
        cancel()
        suggestions = []
        results = []
        status = nil
        guard !term.isEmpty else { return }

        completionTask = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(250)) } catch { return }
            guard let self else { return }
            let completer = MKLocalSearchCompleter()
            completer.resultTypes = [.address, .pointOfInterest]
            if let location { completer.region = searchRegion(around: location) }
            completer.delegate = self
            self.completer = completer
            completer.queryFragment = term
        }
    }

    func completerDidUpdateResults(_ completer: MKLocalSearchCompleter) {
        guard self.completer === completer else { return }
        suggestions = completer.results
        status = nil
    }

    func completer(_ completer: MKLocalSearchCompleter, didFailWithError error: Error) {
        guard self.completer === completer else { return }
        suggestions = []
        status = "暂时无法获取联想地址，可以提交搜索"
    }

    func run(_ request: MKLocalSearch.Request, near location: CLLocation?,
             onSelect: ((MKMapItem) -> Void)? = nil) {
        cancel()
        suggestions = []
        results = []
        searching = true
        status = onSelect == nil ? "正在搜索…" : "正在获取目的地…"

        if let location { request.region = searchRegion(around: location) }
        let search = MKLocalSearch(request: request)
        self.search = search
        Task { [weak self] in
            do {
                let response = try await search.start()
                guard let self, self.search === search else { return }
                self.search = nil
                searching = false
                results = response.mapItems
                status = results.isEmpty ? "没有找到匹配的地点" : nil
                if let onSelect, results.count == 1, let item = results.first {
                    onSelect(item)
                }
            } catch {
                guard let self, self.search === search else { return }
                self.search = nil
                searching = false
                status = "搜索失败，请检查网络后重试"
            }
        }
    }

    func cancel() {
        completionTask?.cancel()
        completionTask = nil
        completer?.cancel()
        completer = nil
        search?.cancel()
        search = nil
        searching = false
    }

    private func searchRegion(around location: CLLocation) -> MKCoordinateRegion {
        MKCoordinateRegion(center: location.coordinate, latitudinalMeters: 40_000, longitudinalMeters: 40_000)
    }
}
