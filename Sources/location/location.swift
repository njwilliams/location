import AppKit
import CoreLocation
import CoreWLAN
import Foundation
import Network

// MARK: - Argument parsing

struct Options {
    var json = false
    var watch = false
    var address = false
    var verbose = false

    static func parse() -> Options {
        var opts = Options()
        for arg in CommandLine.arguments.dropFirst() {
            switch arg {
            case "--json", "-j":
                opts.json = true
            case "--watch", "-w":
                opts.watch = true
            case "--address", "-a":
                opts.address = true
            case "--verbose", "-v":
                opts.verbose = true
            case "--help", "-h":
                printUsage()
                exit(0)
            default:
                fputs("Unknown option: \(arg)\n", stderr)
                printUsage()
                exit(1)
            }
        }
        return opts
    }

    static func printUsage() {
        print("""
        Usage: location [OPTIONS]

        Options:
          -j, --json       Output as JSON
          -w, --watch      Continuously print location updates
          -a, --address    Include reverse-geocoded address
          -v, --verbose    Show extra debugging information
          -h, --help       Show this help message
        """)
    }
}

// MARK: - Network diagnostics

struct NetworkInfo {
    var vpnActive: Bool = false
    var vpnInterfaces: [String] = []
    var wifiActive: Bool = false
    var activeInterfaces: [String] = []

    static func current() -> NetworkInfo {
        var info = NetworkInfo()
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let firstAddr = ifaddr else { return info }
        defer { freeifaddrs(ifaddr) }

        var ptr = firstAddr
        while true {
            let name = String(cString: ptr.pointee.ifa_name)
            let flags = Int32(ptr.pointee.ifa_flags)
            let isUp = (flags & IFF_UP) != 0 && (flags & IFF_RUNNING) != 0

            if isUp {
                if !info.activeInterfaces.contains(name) {
                    info.activeInterfaces.append(name)
                }
                if name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("ppp") {
                    info.vpnActive = true
                    if !info.vpnInterfaces.contains(name) {
                        info.vpnInterfaces.append(name)
                    }
                }
                if name.hasPrefix("en") {
                    info.wifiActive = true
                }
            }

            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        return info
    }
}

// MARK: - Wi-Fi diagnostics

struct WifiAPInfo {
    let ssid: String
    let bssid: String
    let rssi: Int
    let channel: Int
    let band: String
    let noise: Int
    let countryCode: String?
}

struct WifiDiagnostics {
    var interfaceName: String?
    var macAddress: String?
    var countryCode: String?
    var connectedSSID: String?
    var connectedBSSID: String?
    var connectedRSSI: Int = 0
    var connectedNoise: Int = 0
    var connectedChannel: String = "?"
    var nearbyAPs: [WifiAPInfo] = []
    var error: String?

    static func scan() -> WifiDiagnostics {
        var diag = WifiDiagnostics()
        guard let iface = CWWiFiClient.shared().interface() else {
            diag.error = "No Wi-Fi interface found"
            return diag
        }

        diag.interfaceName = iface.interfaceName
        diag.macAddress = iface.hardwareAddress()
        diag.countryCode = iface.countryCode()
        diag.connectedSSID = iface.ssid()
        diag.connectedBSSID = iface.bssid()
        diag.connectedRSSI = iface.rssiValue()
        diag.connectedNoise = iface.noiseMeasurement()

        if let ch = iface.wlanChannel() {
            let bandStr: String
            switch ch.channelBand {
            case .band2GHz: bandStr = "2.4 GHz"
            case .band5GHz: bandStr = "5 GHz"
            case .band6GHz: bandStr = "6 GHz"
            default: bandStr = "?"
            }
            diag.connectedChannel = "\(ch.channelNumber) (\(bandStr))"
        }

        do {
            let networks = try iface.scanForNetworks(withName: nil)
            diag.nearbyAPs = networks.map { net in
                let channelNum = net.wlanChannel?.channelNumber ?? 0
                let band: String
                switch net.wlanChannel?.channelBand {
                case .band2GHz: band = "2.4 GHz"
                case .band5GHz: band = "5 GHz"
                case .band6GHz: band = "6 GHz"
                default: band = "?"
                }
                return WifiAPInfo(
                    ssid: net.ssid ?? "(hidden)",
                    bssid: net.bssid ?? "(redacted)",
                    rssi: net.rssiValue,
                    channel: channelNum,
                    band: band,
                    noise: net.noiseMeasurement,
                    countryCode: net.countryCode
                )
            }.sorted { $0.rssi > $1.rssi }
        } catch {
            diag.error = error.localizedDescription
        }

        return diag
    }
}

// MARK: - Apple WPS lookup

struct WPSResult {
    let bssid: String
    let latitude: Double
    let longitude: Double
    let accuracy: Int
    let channel: Int

    var isFound: Bool { latitude != -180.0 && longitude != -180.0 }

    var estimatedTimezone: String {
        guard isFound else { return "?" }
        let utcOffset = Int(round(longitude / 15.0))
        let offsetStr = "UTC\(utcOffset >= 0 ? "+" : "")\(utcOffset)"

        let lat = latitude, lon = longitude
        var region: String?
        if 24 < lat && lat < 46 && 122 < lon && lon < 154 { region = "Japan" }
        else if 20 < lat && lat < 55 && -130 < lon && lon < -60 {
            if lon > -85 { region = "US East" }
            else if lon > -105 { region = "US Central" }
            else if lon > -115 { region = "US Mountain" }
            else { region = "US Pacific" }
        }
        else if 49 < lat && lat < 61 && -11 < lon && lon < 2 { region = "UK" }
        else if 35 < lat && lat < 72 && -10 < lon && lon < 40 { region = "Europe" }
        else if -45 < lat && lat < -10 && 112 < lon && lon < 155 { region = "Australia" }
        else if 18 < lat && lat < 54 && 73 < lon && lon < 135 { region = "China" }

        if let r = region { return "\(offsetStr) (\(r))" }
        return offsetStr
    }
}

struct AppleWPS {
    static func lookup(bssids: [String]) -> [WPSResult] {
        guard !bssids.isEmpty else { return [] }

        let protoMsg = buildProto(bssids: bssids)
        var header: [UInt8] = [0x00, 0x01, 0x00, 0x05]
        header += Array("en_US".utf8)
        header += [0x00, 0x13]
        header += Array("com.apple.locationd".utf8)
        header += [0x00, 0x0a]
        header += Array("8.1.12B411".utf8)
        header += [0x00, 0x00, 0x00, 0x01, 0x00, 0x00]
        header += [UInt8((protoMsg.count >> 8) & 0xff), UInt8(protoMsg.count & 0xff)]
        let body = Data(header + protoMsg)

        var request = URLRequest(url: URL(string: "https://gs-loc.apple.com/clls/wloc")!)
        request.httpMethod = "POST"
        request.httpBody = body
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("locationd/1756.1.15 CFNetwork/711.5.6 Darwin/14.0.0", forHTTPHeaderField: "User-Agent")

        let sem = DispatchSemaphore(value: 0)
        nonisolated(unsafe) var responseData: Data?
        let task = URLSession.shared.dataTask(with: request) { data, _, _ in
            responseData = data
            sem.signal()
        }
        task.resume()
        _ = sem.wait(timeout: .now() + 10)

        guard let data = responseData, data.count > 10 else { return [] }
        return parseResponse(data)
    }

    private static func buildProto(bssids: [String]) -> [UInt8] {
        var msg: [UInt8] = []
        for bssid in bssids {
            let inner = encodeString(fieldNumber: 1, value: bssid)
            msg += encodeMessage(fieldNumber: 2, data: inner)
        }
        msg += encodeVarintField(fieldNumber: 3, value: 0)
        msg += encodeVarintField(fieldNumber: 4, value: 100)
        return msg
    }

    private static func encodeVarint(_ value: Int) -> [UInt8] {
        var v = value
        var bytes: [UInt8] = []
        repeat {
            var b = UInt8(v & 0x7f)
            v >>= 7
            if v > 0 { b |= 0x80 }
            bytes.append(b)
        } while v > 0
        return bytes
    }

    private static func encodeString(fieldNumber: Int, value: String) -> [UInt8] {
        let encoded = Array(value.utf8)
        let tag = (fieldNumber << 3) | 2
        return encodeVarint(tag) + encodeVarint(encoded.count) + encoded
    }

    private static func encodeMessage(fieldNumber: Int, data: [UInt8]) -> [UInt8] {
        let tag = (fieldNumber << 3) | 2
        return encodeVarint(tag) + encodeVarint(data.count) + data
    }

    private static func encodeVarintField(fieldNumber: Int, value: Int) -> [UInt8] {
        let tag = (fieldNumber << 3) | 0
        return encodeVarint(tag) + encodeVarint(value)
    }

    private static func decodeVarint(_ data: Data, offset: Int) -> (value: Int64, newOffset: Int) {
        var result: Int64 = 0
        var shift = 0
        var off = offset
        while off < data.count {
            let b = data[off]
            result |= Int64(b & 0x7f) << shift
            off += 1
            if (b & 0x80) == 0 { break }
            shift += 7
        }
        return (result, off)
    }

    private static func decodeSInt64(_ value: Int64) -> Int64 {
        if value >= (Int64(1) << 63) { return value &- (Int64(1) << 64) }
        return value
    }

    private static func parseResponse(_ data: Data) -> [WPSResult] {
        var results: [WPSResult] = []
        var offset = 10 // skip response header
        while offset < data.count {
            let (tagByte, newOff) = decodeVarint(data, offset: offset)
            offset = newOff
            let fieldNumber = Int(tagByte >> 3)
            let wireType = Int(tagByte & 0x07)

            if wireType == 2 {
                let (length64, newOff2) = decodeVarint(data, offset: offset)
                offset = newOff2
                let length = Int(length64)
                if fieldNumber == 2 && offset + length <= data.count {
                    let chunk = data[offset..<offset+length]
                    if let result = parseWifiDevice(Data(chunk)) {
                        results.append(result)
                    }
                }
                offset += length
            } else if wireType == 0 {
                let (_, newOff2) = decodeVarint(data, offset: offset)
                offset = newOff2
            } else {
                break
            }
        }
        return results
    }

    private static func parseWifiDevice(_ data: Data) -> WPSResult? {
        var bssid: String?
        var lat: Double = -180, lon: Double = -180, acc: Int = -1, ch: Int = 0
        var offset = 0
        while offset < data.count {
            let (tagByte, newOff) = decodeVarint(data, offset: offset)
            offset = newOff
            let fieldNumber = Int(tagByte >> 3)
            let wireType = Int(tagByte & 0x07)

            if wireType == 0 {
                let (value, newOff2) = decodeVarint(data, offset: offset)
                offset = newOff2
                if fieldNumber == 21 { ch = Int(decodeSInt64(value)) }
            } else if wireType == 2 {
                let (length64, newOff2) = decodeVarint(data, offset: offset)
                offset = newOff2
                let length = Int(length64)
                let chunk = data[offset..<offset+length]
                if fieldNumber == 1 {
                    bssid = String(data: Data(chunk), encoding: .utf8)
                } else if fieldNumber == 2 {
                    var locOff = chunk.startIndex
                    while locOff < chunk.endIndex {
                        let (lt, lo2) = decodeVarint(Data(chunk), offset: locOff - chunk.startIndex)
                        locOff = chunk.startIndex + lo2
                        let lf = Int(lt >> 3)
                        let lw = Int(lt & 0x07)
                        if lw == 0 {
                            let (lv, lo3) = decodeVarint(Data(chunk), offset: locOff - chunk.startIndex)
                            locOff = chunk.startIndex + lo3
                            let sv = decodeSInt64(lv)
                            if lf == 1 { lat = Double(sv) * 1e-8 }
                            else if lf == 2 { lon = Double(sv) * 1e-8 }
                            else if lf == 3 { acc = Int(sv) }
                        } else { break }
                    }
                }
                offset += length
            } else { break }
        }
        guard let b = bssid else { return nil }
        return WPSResult(bssid: b, latitude: lat, longitude: lon, accuracy: acc, channel: ch)
    }
}

// MARK: - Location method inference

func inferMethod(horizontalAccuracy: Double, network: NetworkInfo) -> (method: String, detail: String) {
    if horizontalAccuracy < 0 {
        return ("Unknown", "Invalid accuracy — location may be stale or unavailable")
    } else if horizontalAccuracy <= 100 {
        return ("Wi-Fi positioning",
                "Location derived from nearby Wi-Fi access points via Apple's crowd-sourced AP database. " +
                "This is the most accurate method available on Mac (typically 20-65m).")
    } else if horizontalAccuracy <= 1000 {
        return ("Cell/Mixed positioning",
                "Location derived from a mix of Wi-Fi and/or cell tower data. " +
                "Moderate accuracy suggests limited Wi-Fi AP visibility.")
    } else {
        var detail = "Location derived from IP address geolocation. " +
            "This is very coarse and maps your public IP to a geographic region. " +
            "Accuracy is typically city-level or worse (\(Int(horizontalAccuracy))m radius)."
        if network.vpnActive {
            detail += "\n  ⚠️  VPN detected (\(network.vpnInterfaces.joined(separator: ", ")))! " +
                "IP geolocation will reflect the VPN exit node location, NOT your physical location."
        }
        return ("IP geolocation", detail)
    }
}

// MARK: - Location delegate

final class LocationFetcher: NSObject, CLLocationManagerDelegate, @unchecked Sendable {
    private let manager = CLLocationManager()
    private let options: Options
    private let geocoder = CLGeocoder()
    private var updateCount = 0

    init(options: Options) {
        self.options = options
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    func start() {
        if options.verbose {
            fputs("Authorization status: \(describeAuthStatus(manager.authorizationStatus))\n", stderr)
        }

        if !CLLocationManager.locationServicesEnabled() {
            fputs("Error: Location Services are disabled system-wide.\n", stderr)
            fputs("Enable in System Settings → Privacy & Security → Location Services.\n", stderr)
            exit(1)
        }

        switch manager.authorizationStatus {
        case .notDetermined:
            if options.verbose {
                fputs("Requesting location authorization...\n", stderr)
            }
            manager.requestAlwaysAuthorization()
        case .denied, .restricted:
            fputs("Error: Location Services access denied.\n", stderr)
            fputs("Grant access in System Settings → Privacy & Security → Location Services.\n", stderr)
            exit(1)
        case .authorizedAlways:
            manager.startUpdatingLocation()
        @unknown default:
            manager.startUpdatingLocation()
        }
    }

    // MARK: CLLocationManagerDelegate

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        updateCount += 1

        if options.address {
            geocoder.reverseGeocodeLocation(location) { placemarks, error in
                self.printLocation(location, placemark: placemarks?.first, geocodeError: error)
                if !self.options.watch {
                    exit(0)
                }
            }
        } else {
            printLocation(location, placemark: nil, geocodeError: nil)
            if !options.watch {
                exit(0)
            }
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        if !options.watch {
            exit(1)
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if options.verbose {
            fputs("Authorization changed: \(describeAuthStatus(manager.authorizationStatus))\n", stderr)
        }
        switch manager.authorizationStatus {
        case .denied, .restricted:
            fputs("Error: Location Services access denied.\n", stderr)
            exit(1)
        case .authorizedAlways:
            manager.startUpdatingLocation()
        default:
            break
        }
    }

    // MARK: Output

    private func printLocation(_ location: CLLocation, placemark: CLPlacemark?, geocodeError: Error?) {
        if options.json {
            printJSON(location, placemark: placemark)
        } else {
            printHuman(location, placemark: placemark, geocodeError: geocodeError)
        }
    }

    private func printHuman(_ location: CLLocation, placemark: CLPlacemark?, geocodeError: Error?) {
        let dateFormatter = ISO8601DateFormatter()
        dateFormatter.formatOptions = [.withInternetDateTime]
        let network = NetworkInfo.current()
        let (method, methodDetail) = inferMethod(horizontalAccuracy: location.horizontalAccuracy, network: network)
        let locationAge = Date().timeIntervalSince(location.timestamp)

        if options.watch {
            print("[\(updateCount)] \(dateFormatter.string(from: Date()))")
        }

        print("Location determined at \(dateFormatter.string(from: location.timestamp))")
        if locationAge > 1.0 {
            print("  ⚠️  Location age:     \(String(format: "%.1fs ago", locationAge)) (may be cached)")
        }
        print()
        print("  Latitude:            \(location.coordinate.latitude)")
        print("  Longitude:           \(location.coordinate.longitude)")
        print("  Altitude:            \(formatDistance(location.altitude))")
        print("  Horizontal accuracy: \(formatDistance(location.horizontalAccuracy))")
        print("  Vertical accuracy:   \(formatDistance(location.verticalAccuracy))")
        print("  Speed:               \(formatSpeed(location.speed))")
        print("  Course:              \(formatCourse(location.course))")

        print()
        print("Source Information:")
        if let source = location.sourceInformation {
            print("  Simulated by software: \(source.isSimulatedBySoftware)")
            print("  Produced by accessory: \(source.isProducedByAccessory)")
        } else {
            print("  Source info:           (unavailable)")
        }

        print()
        print("Inferred Method:")
        print("  Method:  \(method)")
        if options.verbose {
            print("  Detail:  \(methodDetail)")
        }

        if options.verbose {
            print()
            print("Network State:")
            print("  Wi-Fi interface up:  \(network.wifiActive)")
            print("  VPN active:          \(network.vpnActive)")
            if network.vpnActive {
                print("  VPN interfaces:      \(network.vpnInterfaces.joined(separator: ", "))")
            }
            print("  All interfaces:      \(network.activeInterfaces.joined(separator: ", "))")
        }

        // Wi-Fi scan + Apple WPS lookup
        print()
        print("Wi-Fi Access Points:")
        let wifi = WifiDiagnostics.scan()
        if let err = wifi.error {
            print("  Error: \(err)")
        } else {
            // Collect all BSSIDs and look them up
            var allBSSIDs: [String] = []
            if let b = wifi.connectedBSSID { allBSSIDs.append(b) }
            for ap in wifi.nearbyAPs where ap.bssid != "(redacted)" {
                if !allBSSIDs.contains(ap.bssid) {
                    allBSSIDs.append(ap.bssid)
                }
            }

            fputs("  Querying Apple WPS for \(allBSSIDs.count) BSSIDs...\n", stderr)
            let wpsResults = AppleWPS.lookup(bssids: allBSSIDs)
            let wpsMap = Dictionary(wpsResults.map { ($0.bssid.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })

            // Print connected network
            if let ssid = wifi.connectedSSID, let bssid = wifi.connectedBSSID {
                let snr = wifi.connectedRSSI - wifi.connectedNoise
                print("  Connected: \(ssid)  (\(bssid))")
                print("    Signal: \(wifi.connectedRSSI) dBm  SNR: \(snr) dB  Channel: \(wifi.connectedChannel)")
                if let wps = wpsMap[bssid.lowercased()], wps.isFound {
                    print("    Apple WPS: \(String(format: "%.6f", wps.latitude)), \(String(format: "%.6f", wps.longitude))  →  \(wps.estimatedTimezone)")
                } else {
                    print("    Apple WPS: not in database")
                }
            }

            print()
            if wifi.nearbyAPs.isEmpty {
                print("  No other APs found nearby.")
            } else {
                // Determine expected timezone from MAJORITY of WPS results
                // for BSSIDs we actually scanned (not the extra nearby APs
                // that Apple's API returns — those would skew the count)
                let scannedBSSIDs = Set(allBSSIDs.map { $0.lowercased() })
                let foundResults = wpsResults.filter { $0.isFound && scannedBSSIDs.contains($0.bssid.lowercased()) }
                let tzCounts = Dictionary(grouping: foundResults, by: { $0.estimatedTimezone })
                let majorityTZ = tzCounts.max(by: { $0.value.count < $1.value.count })?.key
                    ?? WPSResult(bssid: "", latitude: location.coordinate.latitude,
                                 longitude: location.coordinate.longitude, accuracy: 0, channel: 0)
                        .estimatedTimezone
                let deviceTZ = majorityTZ

                // Group APs by physical device (first 4 octets of BSSID)
                struct DeviceGroup {
                    var aps: [(WifiAPInfo, WPSResult?)] = []
                    var prefix: String = ""
                }

                var groups: [String: DeviceGroup] = [:]
                var groupOrder: [String] = []

                for ap in wifi.nearbyAPs {
                    // First 4 octets identify the physical device
                    let octets = ap.bssid.split(separator: ":").map(String.init)
                    let prefix = octets.count >= 4 ? octets[0...3].joined(separator: ":") : ap.bssid
                    let wps = wpsMap[ap.bssid.lowercased()]

                    if groups[prefix] == nil {
                        groups[prefix] = DeviceGroup(prefix: prefix)
                        groupOrder.append(prefix)
                    }
                    groups[prefix]!.aps.append((ap, wps))
                }

                // Table header
                print("    \("SSID".padding(toLength: 20, withPad: " ", startingAt: 0)) \("BSSID".padding(toLength: 18, withPad: " ", startingAt: 0)) \("Band".padding(toLength: 9, withPad: " ", startingAt: 0)) \("RSSI".padding(toLength: 8, withPad: " ", startingAt: 0)) Apple WPS → Timezone")
                print("    \(String(repeating: "─", count: 95))")

                var mismatchAPs: [(WifiAPInfo, WPSResult)] = []

                for prefix in groupOrder {
                    guard let group = groups[prefix] else { continue }
                    let isMulti = group.aps.count > 1

                    for (i, (ap, wps)) in group.aps.enumerated() {
                        let ssidCol = String(ap.ssid.prefix(18)).padding(toLength: 20, withPad: " ", startingAt: 0)
                        let bssidCol = ap.bssid.padding(toLength: 18, withPad: " ", startingAt: 0)
                        let bandCol = ap.band.padding(toLength: 9, withPad: " ", startingAt: 0)
                        let rssiCol = "\(ap.rssi) dBm".padding(toLength: 8, withPad: " ", startingAt: 0)

                        // Show tree connector for grouped entries
                        let connector = isMulti ? (i == group.aps.count - 1 ? "└ " : "├ ") : "  "

                        if let wps = wps, wps.isFound {
                            let tz = wps.estimatedTimezone
                            let marker = tz != deviceTZ ? " ⚠️" : ""
                            print("  \(connector)\(ssidCol) \(bssidCol) \(bandCol) \(rssiCol) \(tz)\(marker)")
                            if tz != deviceTZ {
                                mismatchAPs.append((ap, wps))
                            }
                        } else {
                            print("  \(connector)\(ssidCol) \(bssidCol) \(bandCol) \(rssiCol) —")
                        }
                    }
                }

                if !mismatchAPs.isEmpty {
                    print()
                    print("  ⚠️  TIMEZONE MISMATCH — These APs are mapped to a different region:")
                    // Deduplicate by device prefix
                    var seenPrefixes: Set<String> = []
                    for (ap, wps) in mismatchAPs {
                        let octets = ap.bssid.split(separator: ":").map(String.init)
                        let prefix = octets.count >= 4 ? octets[0...3].joined(separator: ":") : ap.bssid
                        if seenPrefixes.contains(prefix) { continue }
                        seenPrefixes.insert(prefix)
                        print()
                        print("    Device \(prefix):xx:xx  (\(ap.ssid))")
                        print("    Apple maps this to: \(String(format: "%.6f", wps.latitude)), \(String(format: "%.6f", wps.longitude))  →  \(wps.estimatedTimezone)")
                        print("    https://maps.google.com/?q=\(String(format: "%.6f", wps.latitude)),\(String(format: "%.6f", wps.longitude))")
                    }
                    print()
                    print("  This router was likely previously used in another country/city.")
                    print("  Apple's database still maps its BSSIDs to the old location.")
                    print("  Fix: Rename your SSID to end with '_nomap' to opt out of Apple's DB,")
                    print("  then rename back. This forces Apple to re-learn the location.")
                }
            }
        }

        if let placemark = placemark {
            print()
            print("Address:")
            printPlacemark(placemark)
        } else if let err = geocodeError {
            print()
            print("Address: error — \(err.localizedDescription)")
        }

        if options.watch {
            print("---")
        }
    }

    private func printPlacemark(_ pm: CLPlacemark) {
        let parts: [(String, String?)] = [
            ("Name", pm.name),
            ("Street", [pm.subThoroughfare, pm.thoroughfare].compactMap { $0 }.joined(separator: " ")),
            ("City", pm.locality),
            ("State/Province", pm.administrativeArea),
            ("Postal code", pm.postalCode),
            ("Country", pm.country),
            ("ISO country code", pm.isoCountryCode),
            ("Time zone", pm.timeZone?.identifier),
        ]
        for (label, value) in parts {
            if let v = value, !v.isEmpty {
                print("  \(label): \(v)")
            }
        }
    }

    private func printJSON(_ location: CLLocation, placemark: CLPlacemark?) {
        let network = NetworkInfo.current()
        let (method, _) = inferMethod(horizontalAccuracy: location.horizontalAccuracy, network: network)
        let locationAge = Date().timeIntervalSince(location.timestamp)

        let wifi = WifiDiagnostics.scan()
        var allBSSIDs: [String] = []
        if let b = wifi.connectedBSSID { allBSSIDs.append(b) }
        for ap in wifi.nearbyAPs where ap.bssid != "(redacted)" {
            if !allBSSIDs.contains(ap.bssid) { allBSSIDs.append(ap.bssid) }
        }
        let wpsResults = AppleWPS.lookup(bssids: allBSSIDs)
        let wpsMap = Dictionary(wpsResults.map { ($0.bssid.lowercased(), $0) }, uniquingKeysWith: { first, _ in first })

        var dict: [String: Any] = [
            "latitude": location.coordinate.latitude,
            "longitude": location.coordinate.longitude,
            "altitude": location.altitude,
            "horizontalAccuracy": location.horizontalAccuracy,
            "verticalAccuracy": location.verticalAccuracy,
            "speed": location.speed,
            "course": location.course,
            "timestamp": ISO8601DateFormatter().string(from: location.timestamp),
            "locationAgeSec": round(locationAge * 10) / 10,
            "inferredMethod": method,
        ]

        if let source = location.sourceInformation {
            dict["source"] = [
                "simulatedBySoftware": source.isSimulatedBySoftware,
                "producedByAccessory": source.isProducedByAccessory,
            ]
        }

        dict["network"] = [
            "vpnActive": network.vpnActive,
            "vpnInterfaces": network.vpnInterfaces,
        ] as [String: Any]

        var wifiDict: [String: Any] = [
            "connectedSSID": wifi.connectedSSID as Any,
            "connectedBSSID": wifi.connectedBSSID as Any,
            "countryCode": wifi.countryCode as Any,
        ]
        wifiDict["nearbyAPs"] = wifi.nearbyAPs.map { ap -> [String: Any] in
            var entry: [String: Any] = [
                "ssid": ap.ssid,
                "bssid": ap.bssid,
                "rssi": ap.rssi,
                "channel": ap.channel,
                "band": ap.band,
            ]
            if let wps = wpsMap[ap.bssid.lowercased()], wps.isFound {
                entry["appleWPS"] = [
                    "latitude": wps.latitude,
                    "longitude": wps.longitude,
                    "accuracy": wps.accuracy,
                    "timezone": wps.estimatedTimezone,
                ]
            }
            return entry
        }
        dict["wifi"] = wifiDict

        if let pm = placemark {
            var addr: [String: Any] = [:]
            if let v = pm.name { addr["name"] = v }
            if let v = pm.thoroughfare { addr["street"] = [pm.subThoroughfare, v].compactMap { $0 }.joined(separator: " ") }
            if let v = pm.locality { addr["city"] = v }
            if let v = pm.administrativeArea { addr["state"] = v }
            if let v = pm.country { addr["country"] = v }
            if let v = pm.isoCountryCode { addr["isoCountryCode"] = v }
            if let v = pm.timeZone { addr["timeZone"] = v.identifier }
            dict["address"] = addr
        }

        if let data = try? JSONSerialization.data(withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]),
           let str = String(data: data, encoding: .utf8) {
            print(str)
        }
    }

    // MARK: Formatting helpers

    private func formatDistance(_ meters: Double) -> String {
        if meters < 0 { return "unavailable" }
        return String(format: "%.1f m", meters)
    }

    private func formatSpeed(_ speed: Double) -> String {
        if speed < 0 { return "unavailable" }
        return String(format: "%.1f m/s", speed)
    }

    private func formatCourse(_ course: Double) -> String {
        if course < 0 { return "unavailable" }
        return String(format: "%.1f°", course)
    }

    private func describeAuthStatus(_ status: CLAuthorizationStatus) -> String {
        switch status {
        case .notDetermined: return "not determined"
        case .restricted: return "restricted"
        case .denied: return "denied"
        case .authorizedAlways: return "authorized always"
        @unknown default: return "unknown"
        }
    }
}

// MARK: - Entry point

let app = NSApplication.shared
app.setActivationPolicy(.prohibited)

let options = Options.parse()
let fetcher = LocationFetcher(options: options)
fetcher.start()

app.run()
