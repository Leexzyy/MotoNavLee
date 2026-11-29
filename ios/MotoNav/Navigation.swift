import Combine
import AVFoundation
import CoreLocation
import MapKit
import SwiftUI

@MainActor
final class Navigation: NSObject, ObservableObject, @preconcurrency CLLocationManagerDelegate {
    enum Mode { case idle, cruise, guidance }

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
    @Published private(set) var mode = Mode.idle
    @Published private(set) var route: MKRoute?
    @Published private(set) var destination: MKMapItem?
    @Published private(set) var instruction = ""
    @Published private(set) var remaining: Int?
    @Published private(set) var error: String?
    @Published private(set) var planning = false
    @Published private(set) var nextDistance: Int?
    @Published var voiceEnabled = true
    @Published private(set) var basemapStatus: String?
    @Published var screenTheme = UserDefaults.standard.string(forKey: "roundScreenTheme")
        .flatMap(ScreenTheme.init(rawValue:)) ?? .dragonRadar {
        didSet {
            UserDefaults.standard.set(screenTheme.rawValue, forKey: "roundScreenTheme")
            if oldValue.basemapStyle != screenTheme.basemapStyle {
                resetBasemap()
            }
            sendScreenTheme()
            if let location { updateBasemap(at: location) }
        }
    }

    let screen = RoundScreen()
    private let manager = CLLocationManager()
    private let speaker = AVSpeechSynthesizer()
    private var directions: MKDirections?
    private var generation = 0
    private var geometry: RouteGeometry?
    private var frame: UInt16 = 0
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
    private var lastHeading = 0

    override init() {
        super.init()
        manager.delegate = self
        manager.activityType = .automotiveNavigation
        manager.desiredAccuracy = kCLLocationAccuracyBestForNavigation
        manager.distanceFilter = 4
        manager.pausesLocationUpdatesAutomatically = false
    }

    func requestLocation() {
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse: manager.startUpdatingLocation()
        default: error = "请在系统设置中允许 MotoNav 使用定位"
        }
    }

    func suspendIdleLocation() {
        if mode == .idle { manager.stopUpdatingLocation() }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse {
            manager.startUpdatingLocation()
        } else if manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted {
            error = "请在系统设置中允许 MotoNav 使用定位"
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        if (error as? CLError)?.code != .locationUnknown { self.error = "定位失败，请检查定位权限" }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let fix = locations.last, fix.horizontalAccuracy >= 0,
              abs(fix.timestamp.timeIntervalSinceNow) < 12 else { return }
        location = fix
        speed = fix.speed >= 0 ? Int(min(fix.speed * 3.6, 300).rounded()) : nil
        if fix.course >= 0 { lastHeading = Int(fix.course.rounded()) % 360 }
        publishFix(fix)
    }

    func plan(to item: MKMapItem, rerouting: Bool = false) async {
        guard let location, location.horizontalAccuracy <= 100,
              abs(location.timestamp.timeIntervalSinceNow) < 30 else {
            error = "正在等待可用定位，请稍后重试"
            return
        }
        generation += 1
        let requestGeneration = generation
        directions?.cancel()
        let request = MKDirections.Request()
        request.source = MKMapItem(placemark: MKPlacemark(coordinate: location.coordinate))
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
        guard let location, abs(location.timestamp.timeIntervalSinceNow) < 30 else {
            requestLocation()
            error = "正在等待可用定位，请稍后重试"
            return
        }
        mode = newMode
        error = nil
        instruction = newMode == .cruise ? "巡航中" : "沿路线行驶"
        started = Date()
        tripDistance = 0
        maximumSpeed = 0
        tripLocation = nil
        spokenStep = nil
        offRouteFixes = 0
        manager.allowsBackgroundLocationUpdates = true
        manager.showsBackgroundLocationIndicator = true
        manager.startUpdatingLocation()
        syncScreen()
    }

    func stop() {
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

    private func updateBasemap(at fix: CLLocation) {
        guard mode == .guidance, screen.linkReady, let geometry, let style = screenTheme.basemapStyle,
              fix.horizontalAccuracy <= 50, abs(fix.timestamp.timeIntervalSinceNow) < 20,
              basemapTask == nil, Date().timeIntervalSince(lastBasemapRequest) >= 12,
              basemapCenter.map({ $0.distance(from: fix) >= 300 }) ?? true else { return }

        lastBasemapRequest = Date()
        basemapStatus = "正在获取圆屏底图"
        let point = geometry.project(fix.coordinate)
        let origin = ScreenProtocol.Point(x: Int32(point.x.rounded()) - Int32(ScreenBasemap.halfWidth),
                                          y: Int32(point.y.rounded()) + Int32(ScreenBasemap.halfWidth))
        let currentFrame = frame
        basemapTask = Task {
            do {
                let raster = try await ScreenBasemap.make(center: fix.coordinate, frame: currentFrame,
                                                          origin: origin, style: style)
                guard !Task.isCancelled else { return }
                screen.setBasemap(raster)
                basemapCenter = fix
                basemapStatus = "底图已生成"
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
        guard mode != .idle else { return }
        screen.send("#x,\(fix.horizontalAccuracy > 50 ? 1 : 0)", key: "accuracy")
        guard fix.horizontalAccuracy <= 50 else { return }
        let kmh = speed ?? 0
        if let speed { screen.send("#v,\(speed)", key: "speed") }
        if let previous = tripLocation, fix.timestamp > previous.timestamp {
            let travelled = fix.distance(from: previous)
            if travelled < 300 && kmh >= 3 { tripDistance += travelled }
        }
        tripLocation = fix
        maximumSpeed = max(maximumSpeed, kmh)
        guard mode == .guidance, let geometry else { return }

        updateBasemap(at: fix)
        let position = geometry.match(fix.coordinate, near: segment)
        segment = position.segment
        let point = geometry.project(fix.coordinate)
        screen.send("#p,\(frame),\(Int((point.x * 10).rounded())),\(Int((point.y * 10).rounded())),\(lastHeading),\(kmh)", key: "position")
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

    private static func project(_ coordinate: CLLocationCoordinate2D, origin: CLLocationCoordinate2D) -> Point {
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
