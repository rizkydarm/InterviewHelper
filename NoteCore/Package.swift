// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "NoteCore",
    platforms: [
        .macOS("26.0"),
    ],
    products: [
        .library(
            name: "NoteCore",
            targets: ["NoteCore"]
        ),
    ],
    targets: [
        .systemLibrary(name: "CTinyASRSystem", providers: [.apt(["zlib1g-dev"])]),
        .target(
            name: "NoteCore",
            dependencies: ["CTinyASRSystem"]
        ),
        .testTarget(
            name: "NoteCoreTests",
            dependencies: ["NoteCore"]
        ),
    ]
)
