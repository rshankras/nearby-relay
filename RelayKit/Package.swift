// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RelayKit",
    platforms: [.iOS(.v17), .macOS(.v14)],
    products: [
        .library(name: "RelayCore", targets: ["RelayCore"]),
        .library(name: "RelayBLE", targets: ["RelayBLE"]),
    ],
    targets: [
        // Pure logic: messages, signing, storage, sync. No Bluetooth, so it is tested on the Mac.
        .target(name: "RelayCore"),
        // CoreBluetooth transport: carries RelayCore's chunks between two phones.
        .target(name: "RelayBLE", dependencies: ["RelayCore"]),
        // Demo feed server for the Mac: `swift run FeedServer`.
        .executableTarget(name: "FeedServer", dependencies: ["RelayCore"]),
        .testTarget(name: "RelayCoreTests", dependencies: ["RelayCore"]),
    ]
)
