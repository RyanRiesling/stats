//
//  Disk.swift
//  Tests
//
//  Created by Serhiy Mytrovtsiy on 11/10/2026.
//  Using Swift 6.0.
//  Running on macOS 27.0.
//
//  Copyright © 2026 Serhiy Mytrovtsiy. All rights reserved.
//

import XCTest

@testable import Disk

class DiskTests: XCTestCase {
    func testDiskCounterValidation() {
        for value: Any? in [nil, "123", NSNumber(value: true), NSNumber(value: -1), NSNumber(value: 1.5), NSNumber(value: Double.nan), NSNumber(value: Double.infinity)] {
            let activity = ActivityReader.activity(value, previous: 0, elapsed: 1)
            XCTAssertNil(activity.bytes)
            XCTAssertEqual(activity.rate, 0)
        }
        XCTAssertEqual(ActivityReader.activity(NSNumber(value: UInt64.max), previous: nil, elapsed: 1).bytes, UInt64.max)
    }
    
    func testDiskRatesUseElapsedTimeAndAcceptZeroBaseline() {
        let first = ActivityReader.activity(NSNumber(value: 0), previous: nil, elapsed: 0)
        XCTAssertEqual(first.bytes, 0)
        let second = ActivityReader.activity(NSNumber(value: 5_000), previous: first.bytes, elapsed: 2.5)
        XCTAssertEqual(second.rate, 2_000)
        XCTAssertEqual(second.bytes, 5_000)
    }
    
    func testDiskIdleZeroIsValid() {
        let activity = ActivityReader.activity(NSNumber(value: 0), previous: 0, elapsed: 1)
        XCTAssertEqual(activity.rate, 0)
    }
    
    func testDiskCounterFailureRecoversIndependently() {
        let failed = ActivityReader.activity(nil, previous: 100, elapsed: 1)
        let write = ActivityReader.activity(NSNumber(value: 200), previous: 100, elapsed: 1)
        XCTAssertEqual(write.rate, 100)
        
        let recovering = ActivityReader.activity(NSNumber(value: 1_000), previous: failed.bytes, elapsed: 1)
        XCTAssertEqual(recovering.rate, 0)
        let recovered = ActivityReader.activity(NSNumber(value: 1_100), previous: recovering.bytes, elapsed: 1)
        XCTAssertEqual(recovered.rate, 100)
    }
    
    func testDiskCounterRegressionRebaselines() {
        let reset = ActivityReader.activity(NSNumber(value: 50), previous: 1_000, elapsed: 1)
        XCTAssertEqual(reset.rate, 0)
        let activity = ActivityReader.activity(NSNumber(value: 100), previous: reset.bytes, elapsed: 1)
        XCTAssertEqual(activity.rate, 50)
    }
    
    func testDiskInvalidElapsedTimeRebaselines() {
        for elapsed in [0, -1, Double.nan, Double.infinity] {
            let activity = ActivityReader.activity(NSNumber(value: 200), previous: 100, elapsed: elapsed)
            XCTAssertEqual(activity.bytes, 200)
            XCTAssertEqual(activity.rate, 0)
        }
    }
    
    func testDiskNewDriverStartsWithBaseline() {
        let activity = ActivityReader.activity(NSNumber(value: 10_000), previous: nil, elapsed: 1)
        XCTAssertEqual(activity.rate, 0)
    }
    
    func testDiskLargeCountersDoNotOverflow() {
        let read = ActivityReader.activity(NSNumber(value: UInt64.max), previous: UInt64.max - 100, elapsed: 0.000000001)
        let write = ActivityReader.activity(NSNumber(value: UInt64.max), previous: 0, elapsed: 0.000000001)
        XCTAssertEqual(read.rate, 100_000_000_000)
        XCTAssertEqual(write.rate, Int64.max)
    }
    
    func testDiskOldCachedDriveIgnoresRegistryHandle() throws {
        let data = try JSONEncoder().encode(drive(uuid: "volume", BSDName: "disk10s1"))
        var object = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        object["parent"] = 123
        let decoded = try JSONDecoder().decode(drive.self, from: JSONSerialization.data(withJSONObject: object))
        XCTAssertEqual(decoded.uuid, "volume")
        XCTAssertEqual(decoded.BSDName, "disk10s1")
    }
}

final class SpaceScannerTests: XCTestCase {
    private func makeFolder() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        addTeardownBlock { try FileManager.default.removeItem(at: url) }
        return url
    }

    func testNestedHiddenFoldersAndAllocatedBytes() throws {
        let folder = try makeFolder()
        let hidden = folder.appendingPathComponent("project/.cache/.old")
        try FileManager.default.createDirectory(at: hidden, withIntermediateDirectories: true)
        let file = hidden.appendingPathComponent(".payload")
        try Data(repeating: 0x46, count: 65536).write(to: file)

        let scan = try SpaceScanner.scan(folder.path, includeHidden: true)
        let project = try XCTUnwrap(scan.root.children?.first)
        let cache = try XCTUnwrap(project.children?.first)
        let payload = try XCTUnwrap(cache.children?.first?.children?.first)
        XCTAssertEqual(cache.name, ".cache")
        XCTAssertEqual(payload.name, ".payload")
        var info = stat()
        XCTAssertEqual(lstat(file.path, &info), 0)
        XCTAssertEqual(payload.bytes, Int64(info.st_blocks) * 512)
        XCTAssertGreaterThanOrEqual(cache.bytes, payload.bytes)
        XCTAssertEqual(scan.files, 1)
        XCTAssertEqual(scan.folders, 3)

        let visible = try SpaceScanner.scan(folder.path, includeHidden: false)
        XCTAssertEqual(visible.files, 0)
        XCTAssertEqual(visible.root.children?.first?.children?.count, 0)
        XCTAssertLessThan(visible.root.bytes, scan.root.bytes)
    }

    func testLinksAreNotTraversedOrCountedTwice() throws {
        let folder = try makeFolder()
        let file = folder.appendingPathComponent("original")
        try Data(repeating: 1, count: 32768).write(to: file)
        try FileManager.default.linkItem(at: file, to: folder.appendingPathComponent("hardlink"))
        try FileManager.default.createSymbolicLink(at: folder.appendingPathComponent("loop"), withDestinationURL: folder)
        let scan = try SpaceScanner.scan(folder.path, includeHidden: true)
        let entries = try XCTUnwrap(scan.root.children)
        XCTAssertEqual(entries.count, 3)
        XCTAssertEqual(entries.filter { $0.note == .alreadyCounted }.count, 1)
        XCTAssertNil(entries.first { $0.name == "loop" }?.children)
    }

    func testInvalidRootAndCancellation() throws {
        let folder = try makeFolder()
        XCTAssertThrowsError(try SpaceScanner.scan(folder.appendingPathComponent("absent").path, includeHidden: true))
        let file = folder.appendingPathComponent("file")
        try Data().write(to: file)
        XCTAssertThrowsError(try SpaceScanner.scan(file.path, includeHidden: true))
        var checks = 0
        XCTAssertThrowsError(try SpaceScanner.scan(folder.path, includeHidden: true, cancelled: {
            checks += 1
            return checks > 1
        })) { XCTAssertTrue($0 is CancellationError) }
    }
}
