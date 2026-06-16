# `location` — macOS CoreLocation CLI Tool

## Goal
A Swift command-line tool that queries `locationd` via CoreLocation and displays the current location along with **how** the location was determined (source information).

## What We Display

### From `CLLocation`
| Field | Description |
|---|---|
| Latitude / Longitude | WGS 84 coordinates |
| Altitude | Meters above sea level |
| Horizontal accuracy | Radius of uncertainty (m) |
| Vertical accuracy | Altitude uncertainty (m) |
| Speed / Course | m/s and degrees from true north |
| Timestamp | When the fix was obtained |

### From `CLLocationSourceInformation`
| Field | Description |
|---|---|
| `isSimulatedBySoftware` | Whether the location is software-simulated |
| `isProducedByAccessory` | Whether it came from an external accessory (e.g. GPS puck) |

### Reverse Geocode (optional `--address` flag)
Human-readable address via `CLGeocoder`.

---

## Architecture

```
location/
├── Package.swift              # Swift Package Manager manifest (macOS 12+)
├── Sources/
│   └── location/
│       └── main.swift         # Single-file CLI entry point
├── PLAN.md
└── README.md
```

**Single-file approach** — the tool is simple enough to live in one `main.swift`.

---

## Implementation Plan

### Step 1: Create Swift Package
- `swift package init --type executable --name location`
- Set `platforms: [.macOS(.v12)]` in `Package.swift` (macOS 12 is when `sourceInformation` was added)

### Step 2: Implement `main.swift`
1. **Parse arguments**: `--json` (JSON output), `--watch` (continuous updates), `--address` (reverse geocode)
2. **Create a `CLLocationManager`**, set `desiredAccuracy = kCLLocationAccuracyBest`
3. **Use the modern async `CLLocationUpdate.liveUpdates()` API** (requires macOS 14+) OR fall back to delegate pattern for macOS 12–13 compatibility
4. **On receiving a location**:
   - Print coordinates, altitude, accuracy, speed, course, timestamp
   - Read `location.sourceInformation` and print `isSimulatedBySoftware` / `isProducedByAccessory`
   - If `--address`, reverse geocode and print the placemark
5. **Exit** after first location (unless `--watch`)

#### Recommended approach: Delegate pattern (widest compatibility)
```swift
import CoreLocation
import Foundation

class LocationDelegate: NSObject, CLLocationManagerDelegate {
    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        guard let location = locations.last else { return }
        
        // Core location data
        print("Latitude:  \(location.coordinate.latitude)")
        print("Longitude: \(location.coordinate.longitude)")
        // ... accuracy, altitude, speed, course, timestamp
        
        // Source information (macOS 12+)
        if let source = location.sourceInformation {
            print("Simulated by software: \(source.isSimulatedBySoftware)")
            print("Produced by accessory: \(source.isProducedByAccessory)")
        } else {
            print("Source information: unavailable")
        }
        
        exit(0)
    }
}
```

### Step 3: Handle Authorization
- The CLI needs Location Services permission
- Add an `Info.plist` with `NSLocationUsageDescription` (required for macOS CLI tools)
- On first run, macOS will prompt the user to allow access
- Handle `.denied` / `.restricted` states gracefully with clear error messages

### Step 4: Output Formats
- **Default**: Human-readable table
- **`--json`**: Machine-parsable JSON object containing all fields

### Step 5: Build & Install
```bash
swift build -c release
cp .build/release/location /usr/local/bin/location
```

---

## Key Considerations

1. **Wi-Fi must be enabled** — on a Mac without GPS, `locationd` primarily uses Wi-Fi network scanning and IP geolocation. No Wi-Fi = `kCLErrorDomain error 0`.
2. **`locationd` sources on Mac** — typically Wi-Fi positioning, IP-based geolocation, and (on Apple Silicon MacBooks) nearby iPhone/iPad relay. There is no user-accessible API to distinguish *which* of these contributed; `CLLocationSourceInformation` only tells you simulated vs. accessory vs. "normal".
3. **Code signing** — unsigned CLI binaries may be blocked by Gatekeeper. For personal use, `swift build` output works fine. For distribution, sign and notarize.
4. **Privacy** — the tool prints precise coordinates. The README should note this.

---

## Example Output

```
$ location
Location determined at 2026-03-26 14:32:01 +0000

  Latitude:           51.5074
  Longitude:          -0.1278
  Altitude:           11.2 m
  Horizontal accuracy: 65.0 m
  Vertical accuracy:   10.0 m
  Speed:              -1.0 m/s (unavailable)
  Course:             -1.0° (unavailable)

Source Information:
  Simulated by software: false
  Produced by accessory: false

$ location --json
{"latitude":51.5074,"longitude":-0.1278,"altitude":11.2,...,"source":{"simulatedBySoftware":false,"producedByAccessory":false}}
```
