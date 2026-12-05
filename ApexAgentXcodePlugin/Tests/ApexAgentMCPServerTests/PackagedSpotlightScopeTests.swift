import Foundation
import Testing
@testable import ApexAgentMCPServer

@Test("Packaged Spotlight results keep only existing canonical paths in the effective directory")
func packagedSpotlightReturnsOnlyInScopePaths() throws {
    let fs = FileManager.default
    let scratch = fs.temporaryDirectory.appendingPathComponent("scope-\(UUID())", isDirectory: true)
    let root = scratch.appendingPathComponent("selected", isDirectory: true)
    let subdirectory = root.appendingPathComponent("search here", isDirectory: true)
    let sibling = root.appendingPathComponent("separate", isDirectory: true)
    try fs.createDirectory(at: subdirectory, withIntermediateDirectories: true)
    defer { try? fs.removeItem(at: scratch) }
    try fs.createDirectory(at: sibling, withIntermediateDirectories: false)

    let allowed = subdirectory.appendingPathComponent("inside\nwith newline.txt")
    let other = sibling.appendingPathComponent("outside.txt")
    try Data("synthetic local fixture".utf8).write(to: allowed)
    try Data("synthetic local fixture".utf8).write(to: other)
    try fs.createSymbolicLink(at: subdirectory.appendingPathComponent("local alias"), withDestinationURL: allowed)
    try fs.createSymbolicLink(at: subdirectory.appendingPathComponent("other alias"), withDestinationURL: other)
    try fs.createSymbolicLink(at: subdirectory.appendingPathComponent("stale alias"),
                              withDestinationURL: subdirectory.appendingPathComponent("does not exist"))

    // Obtain candidate path bytes from the real on-disk fixture. This verifies
    // the production result filter independently of Spotlight index readiness.
    let candidates = try [subdirectory, sibling].flatMap { directory in
        try fs.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
    }
    #expect(candidates.count == 5)
    let bytes = Data(candidates.flatMap { Array($0.path.utf8) + [0] })
    let scope = try #require(PackagedSpotlightScope(path: root.path))
    let effective = try #require(scope.directory(for: ["directory": subdirectory.path]))
    let paths = try #require(scope.matches(bytes, in: effective))
    #expect(paths == [effective + "/" + allowed.lastPathComponent])
    let solePath = try #require(paths.first)
    let actualID = try fs.attributesOfItem(atPath: solePath)[.systemFileNumber] as? NSNumber
    let expectedID = try fs.attributesOfItem(atPath: allowed.path)[.systemFileNumber] as? NSNumber
    #expect(actualID != nil && actualID == expectedID)
}
