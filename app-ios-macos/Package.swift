// swift-tools-version: 5.9
import PackageDescription

// Framework-free pieces that can run in CI without HomeKit hardware: the
// camera rules, and the accessory server behind virtual cameras.
// The app also compiles these sources directly in its Xcode target.
let package = Package(
    name: "HomecastCameraCore",
    platforms: [.macOS(.v13)],
    targets: [
        .target(name: "CameraCore", path: "Sources/CameraCore"),
        .testTarget(name: "CameraCoreTests", dependencies: ["CameraCore"], path: "Tests/CameraCoreTests"),
        .target(name: "VirtualCameraCore", path: "Sources/VirtualCamera"),
        .testTarget(name: "VirtualCameraTests", dependencies: ["VirtualCameraCore"], path: "Tests/VirtualCameraTests"),
    ]
)
