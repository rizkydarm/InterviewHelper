// swift-tools-version: 5.9

import Foundation
import PackageDescription

let packageDir = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
let tinyASRXCFrameworkPath = packageDir
    .appendingPathComponent("Vendor/CTinyASR.xcframework")
    .path
let requireTinyASR = ProcessInfo.processInfo.environment["INTERVIEW_HELPER_REQUIRE_TINYASR"] == "1"
let includeTinyASR = requireTinyASR || FileManager.default.fileExists(atPath: tinyASRXCFrameworkPath)

var appDependencies: [Target.Dependency] = [
    "CTapInput",
    .product(name: "NoteCore", package: "NoteCore"),
]
var testDependencies: [Target.Dependency] = [
    "CTapInput",
    "InterviewHelperApp",
    .product(name: "NoteCore", package: "NoteCore"),
]
var targets: [Target] = [.target(name: "CTapInput")]

if includeTinyASR {
    targets.append(
        .binaryTarget(
            name: "CTinyASR",
            path: "Vendor/CTinyASR.xcframework"
        )
    )
    appDependencies.append("CTinyASR")
    testDependencies.append("CTinyASR")
}

targets.append(
    .executableTarget(
        name: "InterviewHelperApp",
        dependencies: appDependencies
    )
)
targets.append(
    .testTarget(
        name: "InterviewHelperAppTests",
        dependencies: testDependencies
    )
)

let package = Package(
    name: "InterviewHelperApp",
    platforms: [
        .macOS("26.0"),
    ],
    dependencies: [
        .package(path: "../NoteCore"),
    ],
    targets: targets
)
