// swift-tools-version: 5.9

import PackageDescription

let package = Package(
    name: "InterviewHelperApp",
    platforms: [
        .macOS("26.0"),
    ],
    dependencies: [
        .package(path: "../NoteCore"),
    ],
    targets: [
        .executableTarget(
            name: "InterviewHelperApp",
            dependencies: [
                .product(name: "NoteCore", package: "NoteCore"),
            ]
        ),
        .testTarget(
            name: "InterviewHelperAppTests",
            dependencies: [
                "InterviewHelperApp",
                .product(name: "NoteCore", package: "NoteCore"),
            ]
        ),
    ]
)
