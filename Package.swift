// swift-tools-version:5.9
import PackageDescription
let package = Package(
    name: "PDF To IDML",
    platforms: [.macOS(.v13)],
    targets: [.executableTarget(name: "PDFToIDML", path: "Sources/PDFToIDML")]
)
