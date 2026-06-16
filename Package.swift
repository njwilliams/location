// swift-tools-version: 6.2
import PackageDescription

let package = Package(
    name: "location",
    platforms: [.macOS(.v12)],
    targets: [
        .executableTarget(
            name: "location",
            linkerSettings: [
                .unsafeFlags([
                    "-Xlinker", "-sectcreate",
                    "-Xlinker", "__TEXT",
                    "-Xlinker", "__info_plist",
                    "-Xlinker", "Info.plist",
                ])
            ]
        ),
    ]
)
