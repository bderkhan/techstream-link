// swift-tools-version:5.9
import PackageDescription

let package = Package(
    name: "TechstreamDongle",
    platforms: [.macOS(.v14)],
    products: [
        .library(name: "TechstreamLink", targets: ["TechstreamLink"]),
        .executable(name: "techstream-link", targets: ["techstream-link"])
    ],
    targets: [
        .target(name: "TechstreamLink"),
        // Pretend adapters wired to the virtual car. Not part of the app.
        .target(name: "LinkTestKit", dependencies: ["TechstreamLink"]),
        .executableTarget(
            name: "techstream-link", dependencies: ["TechstreamLink", "LinkTestKit"], exclude: ["Info.plist"],
            // macOS ends a program that uses Bluetooth without this text.
            linkerSettings: [.unsafeFlags(["-Xlinker", "-sectcreate", "-Xlinker", "__TEXT", "-Xlinker", "__info_plist",
                                           "-Xlinker", "Sources/techstream-link/Info.plist"])]
        ),
        .testTarget(name: "TechstreamLinkTests", dependencies: ["TechstreamLink", "LinkTestKit"])
    ]
)
