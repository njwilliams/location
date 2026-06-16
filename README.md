# location

A macOS command-line tool that reports your current location **and explains how
`locationd` worked it out**. It surfaces the raw `CLLocationSourceInformation`,
infers the positioning method, scans the nearby Wi-Fi environment, and queries
Apple's Wi-Fi Positioning Service (WPS) to show what location Apple's database
associates with each access point.

It was built to debug a specific problem: macOS sometimes reporting the wrong
city/timezone (e.g. New York instead of Tokyo) because a nearby router's BSSID
is stale-mapped to another country in Apple's crowd-sourced database.

## What it shows

- **Core location** — latitude, longitude, altitude, accuracy, speed, course,
  timestamp, and location age (flags stale/cached fixes).
- **Source information** — `isSimulatedBySoftware` / `isProducedByAccessory`
  from `CLLocationSourceInformation`.
- **Inferred method** — Wi-Fi positioning, cell/mixed, or IP geolocation, based
  on the reported horizontal accuracy. Warns when a VPN is active.
- **Wi-Fi access points** — every visible AP with SSID, BSSID, band, and signal,
  grouped by physical device (radios from one router share a BSSID prefix).
- **Apple WPS lookup** — for each scanned BSSID, the location Apple's database
  thinks it is at, plus an estimated timezone. APs whose timezone differs from
  the local majority are flagged with ⚠️, pinpointing the AP that may be pulling
  your location to the wrong region.

## Example

```
Location determined at 2026-03-26T00:05:52Z

  Latitude:            35.6812
  Longitude:           139.7671
  Horizontal accuracy: 37.0 m

Inferred Method:
  Method:  Wi-Fi positioning

Wi-Fi Access Points:
    SSID                 BSSID              Band      RSSI     Apple WPS → Timezone
    ───────────────────────────────────────────────────────────────────────────────
    HomeNetwork          00:11:22:aa:bb:c0  2.4 GHz   -63 dBm  UTC-5 (US East) ⚠️
  ├ OfficeWiFi           00:11:22:dd:ee:f0  5 GHz     -82 dBm  UTC+9 (Japan)

  ⚠️  TIMEZONE MISMATCH — These APs are mapped to a different region:
    Device 00:11:22:aa:bb:xx  (HomeNetwork)
    Apple maps this to: 40.7128, -74.0060  →  UTC-5 (US East)
```

## Usage

```
location [OPTIONS]

  -j, --json       Output as JSON
  -w, --watch      Continuously print location updates
  -a, --address    Include reverse-geocoded address
  -v, --verbose    Show extra debugging information (network state, VPN, etc.)
  -h, --help       Show this help message
```

## Building

```sh
./build.sh            # debug build
./build.sh -c release # optimised build
```

`build.sh` compiles with Swift Package Manager, copies the binary into
`Location.app/Contents/MacOS/`, and ad-hoc code-signs the bundle.

Run it from the bundle so macOS grants location access:

```sh
./Location.app/Contents/MacOS/location
```

## Why an `.app` bundle?

macOS will not show a location-permission prompt for a bare CLI binary, and
since macOS Sonoma it redacts Wi-Fi SSID/BSSID from command-line tools. Both
restrictions are lifted only for a **code-signed `.app` bundle** that:

1. declares `NSLocationUsageDescription` (and related keys) in its `Info.plist`,
2. sets `NSPrincipalClass = NSApplication` and runs an `NSApplication` instance,
3. is code-signed (ad-hoc is sufficient for local use).

On first run, grant the app access under **System Settings → Privacy & Security
→ Location Services**. The tool runs as an `LSUIElement` (no Dock icon).

## How the Apple WPS lookup works

The tool sends the scanned BSSIDs to `https://gs-loc.apple.com/clls/wloc` using
the same protobuf-over-HTTP protocol that `locationd` uses. Apple returns the
latitude/longitude it has on record for each BSSID (plus up to ~100 nearby APs).
Coordinates are decoded as `value * 1e-8`; a sentinel of `-180, -180` means the
BSSID is not in Apple's database.

This is based on public reverse-engineering work:

- <https://appelsiini.net/2017/reverse-engineering-location-services/>
- <https://github.com/acheong08/apple-corelocation-experiments>
- <https://github.com/noperator/wifi-unredactor> (the `NSApplication` trick for
  unredacted Wi-Fi info)

## Fixing a wrong location

If your own router is flagged as the mismatch, its BSSID is stale-mapped in
Apple's database (commonly because the router was previously used in another
country). Rename the SSID to end in `_nomap` to opt out of Apple's crowd-sourced
database, then rename it back so Apple re-learns its current location.

## Requirements

- macOS 12+ (`CLLocationSourceInformation` was added in macOS 12)
- Swift toolchain (for building)
- Wi-Fi enabled (Wi-Fi positioning and the WPS lookup both depend on it)
