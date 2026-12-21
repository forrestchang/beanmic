// swift-tools-version: 5.10
import PackageDescription

let package = Package(
    name: "BeanMic",
    platforms: [.macOS(.v14)],
    targets: [
        .target(
            name: "OpenBeanKit",
            path: "Sources/OpenBeanKit"
        ),
        .executableTarget(
            name: "BeanMic",
            dependencies: ["OpenBeanKit"],
            path: "Sources/BeanMic",
            resources: [.embedInCode("Resources/quickstart.svg")]
        ),
        .testTarget(name: "BeanMicTests", dependencies: ["BeanMic"]),
        .testTarget(
            name: "OpenBeanKitTests",
            dependencies: ["OpenBeanKit"],
            path: "Tests/OpenBeanKitTests"
        ),
    ]
)
