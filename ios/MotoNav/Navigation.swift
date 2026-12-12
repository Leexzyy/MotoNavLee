import Combine
import AVFoundation
import CoreLocation
import MapKit
import SwiftUI

@MainActor
final class Navigation: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    enum Mode { case idle, cruise, guidance }

    nonisolated static let navigationAccuracy: CLLocationAccuracy = 50
    static let locationMaxAge: TimeInterval = 20

    static func hasRecentLocation(_ fix: CLLocation, at date: Date = .now) -> Bool {
        CLLocationCoordinate2DIsValid(fix.coordinate) && fix.horizontalAccuracy >= 0
            && abs(fix.timestamp.timeIntervalSince(date)) < locationMaxAge
    }

    enum ScreenTheme: String, CaseIterable, Identifiable {
        case original, viceCity, gta, neon, paper, monochrome, blueprint, pixel, radar, compass, satellite, dragonRadar, arrows

        var id: String { rawValue }

        var title: String {
            switch self {
            case .original: "原版"
            case .viceCity: "罪恶都市"
            case .gta: "GTA5"
            case .neon: "赛博霓虹"
            case .paper: "复古纸地图"
            case .monochrome: "极简黑白"
            case .blueprint: "蓝图"
            case .pixel: "掌机像素"
            case .radar: "雷达"
            case .compass: "寻宝罗盘"
            case .satellite: "卫星图"
            case .dragonRadar: "龙珠雷达"
            case .arrows: "转向箭头"
            }
        }

        var firmwareIndex: Int? {
            self == .arrows ? nil : Self.allCases.firstIndex(of: self)
        }

        var previewColors: (background: Color, road: Color, route: Color) {
            // Same day palettes as the 7.8.11 firmware. Satellite colors illustrate imagery.
            let palettes: [(UInt16, UInt16, UInt16)] = [
                (0xDF1B, 0x4208, 0xA21F), (0xE6D9, 0x3187, 0xF258), (0x3A08, 0x9D15, 0xA2DF),
                (0x0021, 0x04B6, 0xF815), (0xEF18, 0xF5CD, 0xB0A3), (0x0000, 0x39C7, 0xFFFF),
                (0x094B, 0xDF5F, 0xFE87), (0x8E0E, 0xE7DA, 0x08C4), (0x00C1, 0x0B46, 0x57F0),
                (0x0863, 0x29AA, 0xFD80), (0x5B08, 0x8C50, 0x073F), (0x0941, 0x3DA9, 0xFFF0),
                (0x0863, 0x29AA, 0xFFFF)
            ]
            let (background, road, route) = palettes[firmwareIndex ?? 12]
            func color(_ rgb: UInt16) -> Color {
                Color(red: Double((rgb >> 11) & 31) / 31,
                      green: Double((rgb >> 5) & 63) / 63,
                      blue: Double(rgb & 31) / 31)
            }
            return (color(background), color(road), color(route))
        }

        var basemapStyle: ScreenBasemap.Style? {
            switch self {
            case .dragonRadar, .arrows: nil
            case .satellite: .satellite
            default: .roads
            }
        }
    }

    @Published private(set) var location: CLLocation?
    @Published private(set) var speed: Int?
    @Published private(set) var phoneHeading: Int?
    private(set) var nativeMapUsesGCJ02: Bool?
    @Published private(set) var mode = Mode.idle
    @Published private(set) var route: MKRoute?
    @Published private(set) var destination: MKMapItem?
    @Published private(set) var instruction = ""
    @Published private(set) var remaining: Int?
    @Published private(set) var error: String?
    @Published private(set) var planning = false
    @Published private(set) var waitingForLocation = false
    @Published private(set) var nextDistance: Int?
    @Published var voiceEnabled = true
    @Published private(set) var basemapStatus: String?
    @Published private(set) var screenTheme = UserDefaults.standard.string(forKey: "roundScreenTheme")
        .flatMap(ScreenTheme.init(rawValue:)) ?? .dragonRadar {
        didSet {
            UserDefaults.standard.set(screenTheme.rawValue, forKey: "roundScreenTheme")
            if oldValue.basemapStyle != screenTheme.basemapStyle {
                frame &+= 1
                resetBasemap()
                if mode == .guidance { sendRoute() }
            }
            sendScreenTheme()
            if mode != .idle, let location {
                publishScreenPosition(location)
            }
        }
    }

    let screen = RoundScreen()
    private enum LocationAction {
        case start(Mode)
        case plan(MKMapItem)

        var maximumAccuracy: CLLocationAccuracy {
            switch self {
            case .start: Navigation.navigationAccuracy
            case .plan: 100
            }
        }
    }

    private let manager = CLLocationManager()
    private var pendingLocationAction: LocationAction?
    private var locationTimeout: Task<Void, Never>?
    private let speaker = AVSpeechSynthesizer()
    private var directions: MKDirections?
    private var generation = 0
    private var geometry: RouteGeometry?
    private var routeUsesGCJ02 = false
    private var frame = UInt16.random(in: 0...UInt16.max)
    private var cruiseOrigin: CLLocationCoordinate2D?
    private var basemapTask: Task<Void, Never>?
    private var basemapCenter: CLLocation?
    private var lastBasemapRequest = Date.distantPast
    private var segment = 0
    private var spokenStep: Int?
    private var offRouteFixes = 0
    private var lastReroute = Date.distantPast
    private var maximumSpeed = 0
    private var started = Date.distantPast
    private var tripDistance = 0.0
    private var tripLocation: CLLocation?
    private var courseHeading = 0
    private var screenHeading: Int { phoneHeading ?? courseHeading }

    override init() {
        super.init()
        manager.delegate = self
        manager.activityType = .automotiveNavigation
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 4
        manager.headingFilter = 3
        manager.headingOrientation = .portrait
        manager.pausesLocationUpdatesAutomatically = false
    }

    func requestLocation() {
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse: resumeLocationUpdates()
        default: error = "请在系统设置中允许 MotoNav 使用定位"
        }
    }

    func resumeLocationUpdates() {
        guard manager.authorizationStatus == .authorizedAlways
            || manager.authorizationStatus == .authorizedWhenInUse else { return }
        manager.startUpdatingLocation()
        if CLLocationManager.headingAvailable() { manager.startUpdatingHeading() }
    }

    func suspendIdleLocation() {
        if mode == .idle {
            manager.stopUpdatingHeading()
            if !waitingForLocation { manager.stopUpdatingLocation() }
        }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateHeading heading: CLHeading) {
        guard (0...45).contains(heading.headingAccuracy) else { return }
        let degrees = heading.trueHeading >= 0 ? heading.trueHeading : heading.magneticHeading
        guard (0...360).contains(degrees) else { return }
        let rounded = Int(degrees.rounded()) % 360
        guard phoneHeading != rounded else { return }
        phoneHeading = rounded
        if let location { publishScreenPosition(location, refreshBasemap: false) }
    }

    func alignWithNativeMap(center: CLLocationCoordinate2D) -> Bool {
        guard let location, Self.hasRecentLocation(location), location.horizontalAccuracy <= 100 else { return false }
        let mark = CLLocation(latitude: center.latitude, longitude: center.longitude)
        let adjusted = MapCoordinate.gcj02(from: location.coordinate)
        let normalDistance = mark.distance(from: location)
        let adjustedDistance = mark.distance(from: CLLocation(latitude: adjusted.latitude, longitude: adjusted.longitude))
        guard min(normalDistance, adjustedDistance) <= 125 else { return false }
        let useGCJ02 = adjustedDistance + 50 < normalDistance
        if nativeMapUsesGCJ02 != useGCJ02 {
            nativeMapUsesGCJ02 = useGCJ02
            if mode == .cruise {
                cruiseOrigin = mapCoordinate(for: location)
                frame &+= 1
                resetBasemap()
                publishScreenPosition(location)
            }
        }
        return true
    }

    func mapCoordinate(for fix: CLLocation) -> CLLocationCoordinate2D {
        let useGCJ02 = nativeMapUsesGCJ02 ?? (mode == .guidance && routeUsesGCJ02)
        return useGCJ02 ? MapCoordinate.gcj02(from: fix.coordinate) : fix.coordinate
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        switch manager.authorizationStatus {
        case .authorizedAlways, .authorizedWhenInUse:
            resumeLocationUpdates()
            if waitingForLocation {
                if manager.accuracyAuthorization == .reducedAccuracy {
                    cancelLocationWait()
                    error = "请在 iPhone 设置的 MotoNav 定位权限中打开「精确位置」"
                } else {
                    armLocationTimeout()
                }
            }
        case .denied, .restricted:
            location = nil
            speed = nil
            phoneHeading = nil
            manager.stopUpdatingHeading()
            cancelLocationWait()
            error = "请在 iPhone 设置中允许 MotoNav 使用定位"
        default:
            break
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code != .locationUnknown {
            cancelLocationWait()
            self.error = "定位失败，请检查定位权限"
        }
    }

    private func usableLocation(_ fix: CLLocation?, for action: LocationAction) -> CLLocation? {
        guard let fix, Self.hasRecentLocation(fix),
              fix.horizontalAccuracy <= action.maximumAccuracy else { return nil }
        return fix
    }

    private func waitForLocation(_ action: LocationAction) {
        guard manager.authorizationStatus != .denied, manager.authorizationStatus != .restricted else {
            requestLocation()
            return
        }
        if manager.authorizationStatus != .notDetermined, manager.accuracyAuthorization == .reducedAccuracy {
            error = "请在 iPhone 设置的 MotoNav 定位权限中打开「精确位置」"
            return
        }
        pendingLocationAction = action
        waitingForLocation = true
        error = nil
        manager.distanceFilter = kCLDistanceFilterNone
        requestLocation()
        if manager.authorizationStatus != .notDetermined { armLocationTimeout() }
    }

    private func armLocationTimeout() {
        guard locationTimeout == nil else { return }
        locationTimeout = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(30)) } catch { return }
            guard let self, self.waitingForLocation else { return }
            self.cancelLocationWait()
            self.error = "暂未取得准确位置，请到空旷处后重试"
        }
    }

    func cancelLocationWait() {
        pendingLocationAction = nil
        waitingForLocation = false
        locationTimeout?.cancel()
        locationTimeout = nil
        if mode == .idle { manager.distanceFilter = 4 }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last(where: { Self.hasRecentLocation($0) }),
              location.map({ fix.timestamp >= $0.timestamp }) ?? true else { return }
        location = fix
        speed = fix.horizontalAccuracy <= Self.navigationAccuracy && fix.speed >= 0
            ? Int(min(fix.speed * 3.6, 300).rounded()) : nil
        if (0...360).contains(fix.course) { courseHeading = Int(fix.course.rounded()) % 360 }
        if let action = pendingLocationAction, usableLocation(fix, for: action) != nil {
            cancelLocationWait()
            switch action {
            case .start(let mode):
                start(mode)
                return
            case .plan(let item):
                Task { await plan(to: item) }
            }
        }
        publishFix(fix)
    }

    func plan(to item: MKMapItem, rerouting: Bool = false) async {
        guard let location = usableLocation(location, for: .plan(item)) else {
            if rerouting {
                screen.send("#y,0", key: "reroute")
            } else {
                waitForLocation(.plan(item))
            }
            return
        }
        cancelLocationWait()
        generation += 1
        let requestGeneration = generation
        directions?.cancel()
        let request = MKDirections.Request()
        request.source = MKMapItem.forCurrentLocation()
        request.destination = item
        request.transportType = .automobile
        let engine = MKDirections(request: request)
        directions = engine
        planning = true
        error = nil
        defer { if requestGeneration == generation { planning = false } }

        do {
            let response = try await engine.calculate()
            guard requestGeneration == generation else { return }
            guard let result = response.routes.first, let path = RouteGeometry(route: result) else {
                error = "未找到可用的驾车路线"
                return
            }
            route = result
            destination = item
            geometry = path
            routeUsesGCJ02 = MapCoordinate.routeUsesGCJ02(start: path.origin, fix: location)
            segment = 0
            spokenStep = nil
            offRouteFixes = 0
            frame &+= 1
            resetBasemap()
            if mode == .guidance {
                sendRoute()
                if let fix = self.location { publishFix(fix) }
            }
        } catch {
            guard requestGeneration == generation else { return }
            self.error = rerouting ? "重算路线失败，正在保留原路线" : "无法规划驾车路线，请检查网络或更换目的地"
        }
        if rerouting && mode == .guidance { screen.send("#y,0", key: "reroute") }
    }

    func start(_ newMode: Mode) {
        guard newMode != .guidance || geometry != nil else { return }
        guard let location = usableLocation(location, for: .start(newMode)) else {
            waitForLocation(.start(newMode))
            return
        }
        cancelLocationWait()
        mode = newMode
        if newMode == .cruise {
            frame &+= 1
            cruiseOrigin = mapCoordinate(for: location)
            resetBasemap()
            screen.setRoute(nil)
        }
        error = nil
        instruction = newMode == .cruise ? "巡航中" : "沿路线行驶"
        started = Date()
        tripDistance = 0
        maximumSpeed = 0
        tripLocation = nil
        spokenStep = nil
        offRouteFixes = 0
        manager.distanceFilter = kCLDistanceFilterNone
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        resumeLocationUpdates()
        syncScreen()
    }

    func stop() {
        cancelLocationWait()
        generation += 1
        directions?.cancel()
        planning = false
        mode = .idle
        instruction = ""
        remaining = nil
        nextDistance = nil
        tripLocation = nil
        resetBasemap()
        screen.setRoute(nil)
        screen.send("C", key: "navigation")
        speaker.stopSpeaking(at: .immediate)
        manager.distanceFilter = 4
        manager.allowsBackgroundLocationUpdates = false
    }

    func syncScreen() {
        sendScreenTheme()
        switch mode {
        case .idle: screen.send("C", key: "navigation")
        case .cruise: screen.send("#z,1", key: "cruise")
        case .guidance:
            screen.send("#z,0", key: "cruise")
            sendRoute()
        }
        if mode != .idle, let location { publishFix(location) }
    }

    func selectScreenTheme(_ theme: ScreenTheme) {
        if theme == screenTheme, screen.needsBasemapRetry {
            resetBasemap()
        }
        screenTheme = theme
    }

    private func sendScreenTheme() {
        if let index = screenTheme.firmwareIndex {
            screen.send("#t,\(index)", key: "theme")
        }
        screen.send(screenTheme == .arrows ? "#m,0" : "#m,1", key: "map")
    }

    private func resetBasemap() {
        basemapTask?.cancel()
        basemapTask = nil
        basemapCenter = nil
        lastBasemapRequest = .distantPast
        basemapStatus = nil
        screen.setBasemap(nil)
    }

    private func publishScreenPosition(_ fix: CLLocation, refreshBasemap: Bool = true) {
        guard mode != .idle, screen.linkReady, Self.hasRecentLocation(fix),
              fix.horizontalAccuracy <= Self.navigationAccuracy else { return }
        let origin = mode == .cruise ? cruiseOrigin : geometry?.origin
        guard let origin else { return }
        let mapFix = mode == .guidance ? routeLocation(fix) : location(fix, at: mapCoordinate(for: fix))
        let point = RouteGeometry.project(mapFix.coordinate, origin: origin)
        screen.send("#p,\(frame),\(Int((point.x * 10).rounded())),\(Int((point.y * 10).rounded())),\(screenHeading),\(speed ?? 0)", key: "position")
        if refreshBasemap { updateBasemap(at: mapFix, position: point) }
    }

    private func routeLocation(_ fix: CLLocation) -> CLLocation {
        guard routeUsesGCJ02 else { return fix }
        return location(fix, at: MapCoordinate.gcj02(from: fix.coordinate))
    }

    private func location(_ fix: CLLocation, at coordinate: CLLocationCoordinate2D) -> CLLocation {
        CLLocation(coordinate: coordinate, altitude: fix.altitude,
                          horizontalAccuracy: fix.horizontalAccuracy, verticalAccuracy: fix.verticalAccuracy,
                          course: fix.course, speed: fix.speed, timestamp: fix.timestamp)
    }

    private func updateBasemap(at fix: CLLocation, position: RouteGeometry.Point) {
        guard let style = screenTheme.basemapStyle,
              basemapTask == nil, Date().timeIntervalSince(lastBasemapRequest) >= 12,
              basemapCenter.map({ $0.distance(from: fix) >= 300 }) ?? true else { return }

        lastBasemapRequest = Date()
        basemapStatus = "正在获取圆屏底图"
        let origin = ScreenProtocol.Point(x: Int32(position.x.rounded()) - Int32(ScreenBasemap.halfWidth),
                                          y: Int32(position.y.rounded()) + Int32(ScreenBasemap.halfWidth))
        let currentFrame = frame
        basemapTask = Task {
            do {
                let raster = try await ScreenBasemap.make(center: fix.coordinate, frame: currentFrame,
                                                          origin: origin, style: style)
                guard !Task.isCancelled else { return }
                screen.setBasemap(raster)
                basemapCenter = fix
                basemapStatus = nil
            } catch {
                guard !Task.isCancelled else { return }
                basemapStatus = "底图获取失败，将自动重试"
            }
            basemapTask = nil
        }
    }

    private func sendRoute() {
        guard let geometry else { return }
        screen.send("#M1", key: "progress")
        screen.setRoute(geometry.encode(frame: frame))
    }

    private func publishFix(_ fix: CLLocation) {
        guard mode != .idle, Self.hasRecentLocation(fix) else { return }
        let accurate = fix.horizontalAccuracy <= Self.navigationAccuracy
        screen.send(accurate ? "#x,0" : "#x,1", key: "accuracy")
        guard accurate else { return }
        let kmh = speed ?? 0
        if let speed { screen.send("#v,\(speed)", key: "speed") }
        if let previous = tripLocation, fix.timestamp > previous.timestamp {
            let travelled = fix.distance(from: previous)
            if travelled < 300 && kmh >= 3 { tripDistance += travelled }
        }
        tripLocation = fix
        maximumSpeed = max(maximumSpeed, kmh)
        publishScreenPosition(fix)
        guard mode == .guidance, let geometry else { return }

        let position = geometry.match(routeLocation(fix).coordinate, near: segment)
        segment = position.segment
        let distance = max(0, Int((geometry.length - position.along).rounded()))
        remaining = distance
        let minutes = max(1, Double(distance) / max(15, Double(kmh)) * 0.06)
        let arrival = Calendar.current.dateComponents([.hour, .minute], from: Date().addingTimeInterval(minutes * 60))
        screen.send("#e,\(distance),\((arrival.hour ?? 0) * 100 + (arrival.minute ?? 0)),0", key: "trip")

        if distance < 28 && position.offRoute < 30 {
            arrive()
            return
        }
        if let step = geometry.steps.firstIndex(where: { $0.start > position.along + 16 }) {
            let next = geometry.steps[step]
            let meters = max(0, Int((next.start - position.along).rounded()))
            nextDistance = meters
            instruction = next.text
            screen.send("\(next.direction),\(meters)", key: "navigation")
            if meters <= max(45, kmh * 2), spokenStep != step {
                spokenStep = step
                speak("前方\(meters)米，\(next.text)")
            }
        } else {
            nextDistance = distance
            instruction = "驶向目的地"
            screen.send("S,\(distance)", key: "navigation")
        }

        offRouteFixes = position.offRoute > 65 ? offRouteFixes + 1 : 0
        if offRouteFixes >= 3, !planning, Date().timeIntervalSince(lastReroute) > 20, let destination {
            lastReroute = Date()
            screen.send("#y,1", key: "reroute")
            Task { await plan(to: destination, rerouting: true) }
        }
    }

    private func arrive() {
        mode = .idle
        instruction = "已到达目的地"
        remaining = 0
        nextDistance = nil
        manager.distanceFilter = 4
        manager.allowsBackgroundLocationUpdates = false
        resetBasemap()
        screen.setRoute(nil)
        screen.send("#O\(Int(tripDistance))/\(Int(Date().timeIntervalSince(started) / 60))/\(maximumSpeed)", key: "summary")
        screen.send("A,0", key: "navigation")
        speak(instruction)
    }

    private func speak(_ text: String) {
        guard voiceEnabled else { return }
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .voicePrompt, options: [.duckOthers])
        let message = AVSpeechUtterance(string: text)
        message.voice = AVSpeechSynthesisVoice(language: "zh-CN")
        speaker.speak(message)
    }
}

private struct RouteGeometry {
    struct Point {
        var x: Double
        var y: Double
    }

    struct Step {
        let start: Double
        let text: String
        let direction: String
    }

    let origin: CLLocationCoordinate2D
    let points: [Point]
    let cumulative: [Double]
    let steps: [Step]
    var length: Double { cumulative.last ?? 0 }

    init?(route: MKRoute) {
        let polyline = route.polyline
        guard polyline.pointCount >= 2 else { return nil }
        var coordinates = Array(repeating: CLLocationCoordinate2D(), count: polyline.pointCount)
        polyline.getCoordinates(&coordinates, range: NSRange(location: 0, length: coordinates.count))
        let anchor = coordinates[0]
        origin = anchor
        let vertices = coordinates.map { Self.project($0, origin: anchor) }
        points = vertices
        var distances = [0.0]
        for (a, b) in zip(vertices, vertices.dropFirst()) {
            distances.append(distances.last! + hypot(b.x - a.x, b.y - a.y))
        }
        cumulative = distances
        var lastIndex = 0
        var instructions: [Step] = []
        for step in route.steps where !step.instructions.isEmpty && step.polyline.pointCount > 0 {
            var start = CLLocationCoordinate2D()
            step.polyline.getCoordinates(&start, range: NSRange(location: 0, length: 1))
            let p = Self.project(start, origin: anchor)
            let nearest = (lastIndex..<vertices.count).min {
                hypot(vertices[$0].x - p.x, vertices[$0].y - p.y) < hypot(vertices[$1].x - p.x, vertices[$1].y - p.y)
            } ?? lastIndex
            lastIndex = nearest
            let before = vertices[max(0, nearest - 1)]
            let after = vertices[min(vertices.count - 1, nearest + 1)]
            let current = vertices[nearest]
            let inHeading = atan2(current.y - before.y, current.x - before.x)
            let outHeading = atan2(after.y - current.y, after.x - current.x)
            let angle = atan2(sin(outHeading - inHeading), cos(outHeading - inHeading)) * 180 / .pi
            let words = step.instructions.lowercased()
            let direction: String
            if words.contains("掉头") || words.contains("u-turn") { direction = "U" }
            else if words.contains("向左") || words.contains("左转") || words.contains("left") { direction = "L" }
            else if words.contains("向右") || words.contains("右转") || words.contains("right") { direction = "R" }
            else if angle > 30 { direction = "L" }
            else if angle < -30 { direction = "R" }
            else { direction = "S" }
            instructions.append(Step(start: distances[nearest], text: step.instructions, direction: direction))
        }
        steps = instructions
    }

    func project(_ coordinate: CLLocationCoordinate2D) -> Point {
        Self.project(coordinate, origin: origin)
    }

    static func project(_ coordinate: CLLocationCoordinate2D, origin: CLLocationCoordinate2D) -> Point {
        let dlon = (coordinate.longitude - origin.longitude + 540).truncatingRemainder(dividingBy: 360) - 180
        return Point(x: dlon * 111_319.49 * cos(origin.latitude * .pi / 180),
                     y: (coordinate.latitude - origin.latitude) * 111_319.49)
    }

    func match(_ coordinate: CLLocationCoordinate2D, near last: Int) -> (segment: Int, along: Double, offRoute: Double) {
        let fix = project(coordinate)
        var best = (segment: last, along: cumulative[last], offRoute: Double.infinity)
        let search = max(0, last - 8)..<min(points.count - 1, last + 240)
        for i in search {
            let a = points[i], b = points[i + 1]
            let dx = b.x - a.x, dy = b.y - a.y
            let squared = dx * dx + dy * dy
            guard squared > 0 else { continue }
            let fraction = min(1, max(0, ((fix.x - a.x) * dx + (fix.y - a.y) * dy) / squared))
            let distance = hypot(fix.x - a.x - fraction * dx, fix.y - a.y - fraction * dy)
            if distance < best.offRoute {
                best = (i, cumulative[i] + fraction * sqrt(squared), distance)
            }
        }
        return best
    }

    func encode(frame: UInt16) -> Data? {
        let stride = max(1, (points.count + 5998) / 5999)
        let sampled = points.enumerated().compactMap { index, point in
            index.isMultiple(of: stride) || index == points.count - 1 ? point : nil
        }
        return ScreenProtocol.route(frame: frame, points: sampled.map {
            ScreenProtocol.Point(x: Int32($0.x.rounded()), y: Int32($0.y.rounded()))
        })
    }
}

private enum MapCoordinate {
    static func routeUsesGCJ02(start: CLLocationCoordinate2D, fix: CLLocation) -> Bool {
        // MapKit may snap the source to a nearby road. Only select the conversion when
        // it substantially reduces the discrepancy and places the fix near the route.
        let converted = gcj02(from: fix.coordinate)
        let routeStart = CLLocation(latitude: start.latitude, longitude: start.longitude)
        let convertedFix = CLLocation(latitude: converted.latitude, longitude: converted.longitude)
        let adjustedDistance = routeStart.distance(from: convertedFix)
        return adjustedDistance <= max(100, fix.horizontalAccuracy * 2)
            && routeStart.distance(from: fix) - adjustedDistance > 100
    }

    // Ported from the upstream Android MapGeo.wgsToGcj.
    static func gcj02(from coordinate: CLLocationCoordinate2D) -> CLLocationCoordinate2D {
        let latitude = coordinate.latitude
        let longitude = coordinate.longitude
        guard (0.8293...55.8271).contains(latitude), (72.004...137.8347).contains(longitude) else {
            return coordinate
        }
        let x = longitude - 105
        let y = latitude - 35
        let pi = Double.pi
        let common = (20 * sin(6 * x * pi) + 20 * sin(2 * x * pi)) * 2 / 3
        var north = -100 + 2 * x + 3 * y + 0.2 * y * y + 0.1 * x * y + 0.2 * sqrt(abs(x))
        north += common + (20 * sin(y * pi) + 40 * sin(y / 3 * pi)) * 2 / 3
        north += (160 * sin(y / 12 * pi) + 320 * sin(y * pi / 30)) * 2 / 3
        var east = 300 + x + 2 * y + 0.1 * x * x + 0.1 * x * y + 0.1 * sqrt(abs(x))
        east += common + (20 * sin(x * pi) + 40 * sin(x / 3 * pi)) * 2 / 3
        east += (150 * sin(x / 12 * pi) + 300 * sin(x / 30 * pi)) * 2 / 3
        let radians = latitude * pi / 180
        let eccentricity = 0.00669342162296594323
        let sine = sin(radians)
        let magic = 1 - eccentricity * sine * sine
        let root = sqrt(magic)
        let axis = 6_378_245.0
        let latitudeOffset = north * 180 * magic * root / (axis * (1 - eccentricity) * pi)
        let longitudeOffset = east * 180 * root / (axis * cos(radians) * pi)
        return CLLocationCoordinate2D(latitude: latitude + latitudeOffset, longitude: longitude + longitudeOffset)
    }
}
