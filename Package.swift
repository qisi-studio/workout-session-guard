// swift-tools-version: 6.0
import PackageDescription

let package = Package(
    name: "WorkoutSessionGuard",
    platforms: [.iOS(.v17), .watchOS(.v10), .macOS(.v14)],
    products: [.library(name: "WorkoutSessionGuard", targets: ["WorkoutSessionGuard"])],
    targets: [
        .target(name: "WorkoutSessionGuard"),
        .testTarget(name: "WorkoutSessionGuardTests", dependencies: ["WorkoutSessionGuard"]),
    ]
)
