// swift-tools-version: 5.8
import PackageDescription

let package = Package(
    name: "CmdTab",
    platforms: [
        .macOS(.v13)
    ],
    products: [
        .executable(name: "CmdTab", targets: ["CmdTab"])
    ],
    targets: [
        .executableTarget(
            name: "CmdTab",
            path: "Sources/CmdTab"
        )
    ]
)
