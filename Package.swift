// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "Muffle",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "MuffleWire", targets: ["MuffleWire"]),
        .executable(name: "muffle", targets: ["muffle"]),
        .executable(name: "MuffleApp", targets: ["MuffleApp"]),  // not "Muffle": clashes with "muffle" on case-insensitive disks
    ],
    dependencies: [
        // Automatic updates for the menu bar app. The only outside dependency (MIT).
        .package(url: "https://github.com/sparkle-project/Sparkle", exact: "2.10.1"),
    ],
    targets: [
        // Wire format and link logic only: no Bluetooth, no UI, so every rule is testable on any Mac.
        .target(name: "MuffleWire"),
        // IOBluetooth: finding the headphones and owning the RFCOMM channel.
        .target(
            name: "MuffleLink",
            dependencies: ["MuffleWire"],
            linkerSettings: [.linkedFramework("IOBluetooth"), .linkedFramework("CoreBluetooth")]),
        .executableTarget(name: "muffle", dependencies: ["MuffleLink", "MuffleWire"]),
        .executableTarget(
            name: "MuffleApp",
            dependencies: ["MuffleLink", "MuffleWire", .product(name: "Sparkle", package: "Sparkle")],
            // Sparkle.framework is copied into Muffle.app/Contents/Frameworks by scripts/build-app.sh.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-rpath", "-Xlinker", "@executable_path/../Frameworks"])]),
        .testTarget(name: "MuffleWireTests", dependencies: ["MuffleWire"]),
        .testTarget(name: "MuffleLinkTests", dependencies: ["MuffleLink", "MuffleWire"]),
        .testTarget(name: "MuffleAppTests", dependencies: ["MuffleApp", "MuffleLink", "MuffleWire"]),
    ]
)
