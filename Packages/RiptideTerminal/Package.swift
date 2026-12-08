// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "RiptideTerminal",
    platforms: [.iOS(.v18)],
    products: [
        .library(name: "RiptideTerminal", targets: ["RiptideTerminal"]),
    ],
    targets: [
        .binaryTarget(
            name: "GhosttyVt",
            url: "https://release.files.ghostty.org/libghostty-vt/1.0.2/ghostty-vt-1.0.2.xcframework.zip",
            checksum: "15477209ce86ad1c944f217e925c84acf796ecc51aba7a935aaa1a7769890bd6"
        ),
        .target(
            name: "RiptideTerminal",
            dependencies: [.target(name: "GhosttyVt")],
            path: "Sources/RiptideTerminal",
            swiftSettings: [
                .swiftLanguageMode(.v5),
                .enableUpcomingFeature("InternalImportsByDefault"),
            ],
            linkerSettings: [
                .linkedFramework("CoreText"),
                .linkedFramework("UIKit"),
            ]
        ),
    ]
)
