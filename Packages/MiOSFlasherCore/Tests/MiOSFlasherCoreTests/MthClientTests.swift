import XCTest
import Foundation
@testable import MiOSFlasherCore

/// In-memory stand-in for the dashboard theme service (MTH1, port 16869).
final class FakeRpcChannel: RpcChannel {
    let label: String
    var maxThemeBytes = 1_048_576
    var activeSlot = 3
    var installedSlot = -1
    var assignedSlot = 3
    var catalogSeq: UInt32 = 77
    var commitStatus: Int = 0
    var lastDataOffset = 0
    var lastDataLength = 0
    var uploadedBytes = [UInt8]()
    var calls: [UInt8] = []
    var fsStatus = 0
    var fsReclaimed: UInt32 = 0
    var fsReclaimedFiles = 0
    var fsEntries: [(name: String, isDir: Bool, tag: Int, size: UInt32)] = []
    var fsDeletedPaths: [String] = []
    var verifiedSlots: Set<Int> = []
    var catalogSlots: [(slot: Int, used: Bool, crc: UInt32, size: Int, slug: String)] = []
    var selectStatus = 0
    var selectFailuresRemaining = 0
    var selectFailureSwitches = true
    var rangeStatus = 0
    var rangeCapacityDah = 0
    var rangeState = 0
    var rangeFlags = 0
    var lastRangeSetSlot = -1
    var lastRangeSetOffset = -1

    init(label: String = "TCP 16869") {
        self.label = label
    }

    /// Builds the fixed 24-byte MTH1 response header, then appends `body`.
    private func response(op: UInt8, slot: Int, status: Int, reqId: UInt32, offset: Int, length: Int, crc: UInt32, body: [UInt8]) -> [UInt8] {
        var out = LE.u32(Int(MthClient.magic))
        out.append(1)
        out.append(op | 0x80)
        out.append(UInt8(slot & 0xFF))
        out.append(UInt8(status & 0xFF))
        out.append(contentsOf: LE.u32(Int(reqId)))
        out.append(contentsOf: LE.u32(offset))
        out.append(contentsOf: LE.u32(length))
        out.append(contentsOf: LE.u32(Int(crc)))
        out.append(contentsOf: body)
        return out
    }

    func exchange(_ packet: [UInt8], timeout: TimeInterval) throws -> [UInt8] {
        let op = packet[5]
        calls.append(op)
        let reqId = packet.u32le(at: 8)
        let slot = Int(packet[6])
        let offset = Int(packet.i32le(at: 12))
        let length = Int(packet.i32le(at: 16))
        let payload = packet.count > 24 ? Array(packet[24...]) : []

        switch MthClient.Op(rawValue: op) {
        case .hello:
            return response(op: op, slot: 0, status: 0, reqId: reqId, offset: maxThemeBytes, length: 1, crc: 0, body: [])
        case .list:
            var slots = [UInt8](repeating: 0, count: 512)
            if !catalogSlots.isEmpty {
                for entry in catalogSlots {
                    let base = entry.slot * 64
                    slots[base] = entry.used ? 1 : 0
                    slots[base + 3] = verifiedSlots.contains(entry.slot) ? 1 : 0
                    let size = LE.u32(entry.size)
                    for i in 0..<4 { slots[base + 4 + i] = size[i] }
                    let crc = LE.u32(Int(entry.crc))
                    for i in 0..<4 { slots[base + 8 + i] = crc[i] }
                    let slug = [UInt8](entry.slug.utf8)
                    for i in 0..<min(slug.count, 19) { slots[base + 12 + i] = slug[i] }
                }
                return response(op: op, slot: activeSlot, status: 0, reqId: reqId,
                                offset: 0, length: 512, crc: catalogSeq, body: slots)
            }
            for index in 0..<8 {
                let base = index * 64
                let used = index == assignedSlot
                slots[base] = used ? 1 : 0
                slots[base + 3] = verifiedSlots.contains(index) ? 1 : 0
                if used {
                    let size = LE.u32(uploadedBytes.count)
                    for i in 0..<4 { slots[base + 4 + i] = size[i] }
                    let crc = LE.u32(Int(CRC32.checksum(uploadedBytes)))
                    for i in 0..<4 { slots[base + 8 + i] = crc[i] }
                    let slug = [UInt8]("eva_system01".utf8)
                    for i in 0..<slug.count { slots[base + 12 + i] = slug[i] }
                    let title = [UInt8]("EVA 战术蜂窝".utf8)
                    for i in 0..<title.count { slots[base + 32 + i] = title[i] }
                }
            }
            return response(op: op, slot: activeSlot, status: 0, reqId: reqId,
                            offset: 0, length: 512, crc: catalogSeq, body: slots)
        case .begin:
            return response(op: op, slot: assignedSlot, status: 0, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
        case .data:
            if dataStatus != 0 {
                return response(op: op, slot: assignedSlot, status: dataStatus, reqId: reqId, offset: offset, length: 0, crc: 0, body: [])
            }
            lastDataOffset = offset
            lastDataLength = length
            uploadedBytes.append(contentsOf: payload)
            return response(op: op, slot: assignedSlot, status: 0, reqId: reqId,
                            offset: offset + length, length: 0, crc: 0, body: [])
        case .commit:
            if commitStatus != 0 {
                return response(op: op, slot: assignedSlot, status: commitStatus, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
            }
            installedSlot = slot
            activeSlot = slot
            return response(op: op, slot: activeSlot, status: 0, reqId: reqId, offset: installedSlot, length: 0, crc: 0, body: [])
        case .select:
            if selectStatus != 0 {
                return response(op: op, slot: slot, status: selectStatus, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
            }
            if selectFailuresRemaining > 0 {
                // 车机已切换，但应答在回程丢失/超时
                selectFailuresRemaining -= 1
                if selectFailureSwitches { activeSlot = slot }
                throw NinebotError.transport("SELECT 应答超时")
            }
            activeSlot = slot
            return response(op: op, slot: slot, status: 0, reqId: reqId, offset: 0, length: 0, crc: catalogSeq, body: [])
        case .fsStat:
            if fsStatus != 0 {
                return response(op: op, slot: slot, status: fsStatus, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
            }
            var body = [UInt8](repeating: 0, count: 24)
            let fields: [UInt32] = [4_194_304, 1_048_576, 3_145_728, 1_500_000, 65_536]
            for (idx, value) in fields.enumerated() {
                let bytes = LE.u32(Int(value))
                for i in 0..<4 { body[idx * 4 + i] = bytes[i] }
            }
            let block = LE.u32(4096)
            body[20] = block[0]
            body[21] = block[1]
            body[22] = UInt8(fsEntries.filter { !$0.isDir && $0.tag != 0 }.count & 0xFF)
            body[23] = UInt8(fsEntries.filter { $0.tag == 2 }.count & 0xFF)
            let reclaimed = slot == 1 ? fsReclaimed : 0
            let reclaimedFiles = slot == 1 ? fsReclaimedFiles : 0
            return response(op: op, slot: reclaimedFiles, status: 0, reqId: reqId, offset: Int(reclaimed), length: 24, crc: 0, body: body)
        case .fsList:
            if fsStatus != 0 {
                return response(op: op, slot: 0, status: fsStatus, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
            }
            var body = [UInt8]()
            for entry in fsEntries {
                var rec = [UInt8](repeating: 0, count: 72)
                let size = LE.u32(Int(entry.size))
                for i in 0..<4 { rec[i] = size[i] }
                rec[4] = entry.isDir ? 1 : 0
                rec[5] = UInt8(entry.tag & 0xFF)
                let nameBytes = Array(entry.name.utf8)
                for i in 0..<min(nameBytes.count, 63) { rec[8 + i] = nameBytes[i] }
                body.append(contentsOf: rec)
            }
            return response(op: op, slot: 0, status: 0, reqId: reqId, offset: fsEntries.count, length: body.count, crc: 0, body: body)
        case .fsDelete:
            if fsStatus != 0 {
                return response(op: op, slot: 0, status: fsStatus, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
            }
            let path = String(decoding: payload.dropLast(), as: UTF8.self)
            fsDeletedPaths.append(path)
            return response(op: op, slot: 0, status: 0, reqId: reqId, offset: 4096, length: 0, crc: 0, body: [])
        case .rangeGet, .rangeSet:
            if rangeStatus != 0 {
                return response(op: op, slot: 0, status: rangeStatus, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
            }
            if op == MthClient.Op.rangeSet.rawValue {
                lastRangeSetSlot = slot
                lastRangeSetOffset = offset
                if offset == 0 {
                    rangeCapacityDah = 0
                    rangeState = 0
                    rangeFlags = 0
                } else {
                    rangeCapacityDah = offset
                    rangeState = 2
                    rangeFlags = 1 | 2 | 8
                }
            }
            var body = [UInt8](repeating: 0, count: 32)
            func putU16(_ value: Int, at index: Int) {
                let bytes = LE.u32(value & 0xFFFF)
                body[index] = bytes[0]
                body[index + 1] = bytes[1]
            }
            func putU32(_ value: Int, at index: Int) {
                let bytes = LE.u32(value)
                for i in 0..<4 { body[index + i] = bytes[i] }
            }
            putU16(rangeCapacityDah, at: 0)
            body[2] = UInt8(rangeState & 0xFF)
            body[3] = UInt8(rangeFlags & 0xFF)
            putU16(4600, at: 4)                 // qEff: 460.0 mAh/km
            putU16(560, at: 6)                  // cEff: 56.0 Ah
            putU16(620, at: 8)                  // fullRange: 62.0 km
            putU16(580, at: 10)                 // dispRange: 58.0 km
            putU16(600, at: 12)                 // targetRange: 60.0 km
            putU16(520, at: 14)                 // stockRange: 52.0 km
            putU16(350, at: 16)                 // learnedMaturity: 35.0 km
            putU16((-5) & 0xFFFF, at: 18)       // ambientTemp: -5 °C
            putU32(1234, at: 20)                // lifetimeKm
            putU16(5120, at: 24)                // liveVolt: 51.20 V
            body[26] = 25                       // reservePctX4: 6.25 %
            body[27] = 30                       // coldWeightPct: 30 %
            putU32(42, at: 28)                  // seq
            return response(op: op, slot: 0, status: 0, reqId: reqId, offset: 0, length: 32, crc: 0, body: body)
        case .delete, .abort, .none:
            return response(op: op, slot: slot, status: 0, reqId: reqId, offset: 0, length: 0, crc: 0, body: [])
        }
    }

    var dataStatus = 0

    func close() {}
}

final class MthClientTests: XCTestCase {
    private func themeFixture() throws -> [UInt8] {
        let base = URL(fileURLWithPath: #filePath).deletingLastPathComponent().appendingPathComponent("Fixtures")
        let url = base.appendingPathComponent("eva_system01.ntm")
        guard FileManager.default.fileExists(atPath: url.path) else {
            throw XCTSkip("第三方主题夹具未随仓库分发：eva_system01.ntm")
        }
        return [UInt8](try Data(contentsOf: url))
    }

    func testUploadRoundTrip() throws {
        let channel = FakeRpcChannel()
        let client = MthClient(channel: channel)
        let data = try themeFixture()
        let package = try NtmPackage.validate(data)

        var lastProgress = 0
        let slot = try client.upload(package, data: data, autoActivate: true) { offset, total, _ in
            XCTAssertEqual(total, data.count)
            lastProgress = offset
        }
        XCTAssertEqual(slot, 3)
        XCTAssertEqual(lastProgress, data.count)
        XCTAssertEqual(channel.uploadedBytes, data)
        XCTAssertEqual(channel.installedSlot, 3)
        XCTAssertEqual(channel.calls.first, MthClient.Op.hello.rawValue)
        XCTAssertEqual(channel.calls.last, MthClient.Op.commit.rawValue)
    }

    func testUploadRejectsFatalStatus() throws {
        let channel = FakeRpcChannel()
        channel.commitStatus = MthStatus.moving.rawValue
        let client = MthClient(channel: channel)
        let data = try themeFixture()
        let package = try NtmPackage.validate(data)
        XCTAssertThrowsError(try client.upload(package, data: data, autoActivate: true)) { error in
            XCTAssertTrue(error.localizedDescription.contains("车速未归零"), error.localizedDescription)
        }
        XCTAssertTrue(channel.calls.contains(MthClient.Op.abort.rawValue))
    }

    func testCatalogParsing() throws {
        let channel = FakeRpcChannel()
        channel.uploadedBytes = [1, 2, 3, 4]
        let client = MthClient(channel: channel)
        let catalog = try client.catalog()
        XCTAssertEqual(catalog.activeSlot, 3)
        XCTAssertEqual(catalog.maxThemeBytes, 1_048_576)
        XCTAssertEqual(catalog.seq, 77)
        XCTAssertEqual(catalog.slots.count, 8)
        XCTAssertEqual(catalog.slots[3].slug, "eva_system01")
        XCTAssertEqual(catalog.slots[3].size, 4)
        XCTAssertTrue(catalog.slots[3].used)
        XCTAssertFalse(catalog.slots[0].used)
        XCTAssertFalse(catalog.slots[3].verified)
    }

    func testCatalogParsesVerifiedFlag() throws {
        let channel = FakeRpcChannel()
        channel.catalogSlots = [
            (slot: 2, used: true, crc: 0xDEAD_BEEF, size: 4096, slug: "xiaomi_os"),
            (slot: 5, used: true, crc: 0x1234_5678, size: 1024, slug: "bmw_id8"),
        ]
        channel.verifiedSlots = [2]
        let client = MthClient(channel: channel)
        let catalog = try client.catalog()
        XCTAssertTrue(catalog.slots[2].verified)
        XCTAssertFalse(catalog.slots[5].verified)
        XCTAssertEqual(catalog.slots[2].slug, "xiaomi_os")
    }

    func testSelectReconcilesAfterResponseTimeout() throws {
        let channel = FakeRpcChannel()
        channel.activeSlot = 2
        channel.catalogSlots = [
            (slot: 5, used: true, crc: 0x1234_5678, size: 1024, slug: "eva_system01"),
        ]
        channel.selectFailuresRemaining = 1
        let client = MthClient(channel: channel)
        client.channelFactory = { channel }
        let result = try client.select(slot: 5, expectedSeq: 77, expectedCrc: 0x1234_5678, enforceIdentity: true)
        XCTAssertEqual(result.activeSlot, 5)
        XCTAssertEqual(result.seq, 77)
        XCTAssertTrue(result.reconciled)
        XCTAssertEqual(Array(channel.calls.suffix(2)), [MthClient.Op.select.rawValue, MthClient.Op.list.rawValue])
    }

    func testSelectDoesNotReconcileWhenTargetNotActive() throws {
        let channel = FakeRpcChannel()
        channel.activeSlot = 2
        channel.catalogSlots = [
            (slot: 5, used: true, crc: 0x1234_5678, size: 1024, slug: "eva_system01"),
        ]
        channel.selectFailuresRemaining = 1
        channel.selectFailureSwitches = false
        let client = MthClient(channel: channel)
        client.channelFactory = { channel }
        XCTAssertThrowsError(try client.select(slot: 5, expectedSeq: 77, expectedCrc: 0x1234_5678, enforceIdentity: true))
    }

    func testSelectStatusErrorIsNotReconciled() throws {
        let channel = FakeRpcChannel()
        channel.activeSlot = 5
        channel.catalogSlots = [
            (slot: 5, used: true, crc: 0x1234_5678, size: 1024, slug: "eva_system01"),
        ]
        channel.selectStatus = 2
        let client = MthClient(channel: channel)
        client.channelFactory = { channel }
        XCTAssertThrowsError(try client.select(slot: 5, expectedSeq: 77, expectedCrc: 0x1234_5678, enforceIdentity: true)) { error in
            XCTAssertTrue(error is MthStatusError)
        }
        XCTAssertFalse(channel.calls.contains(MthClient.Op.list.rawValue))
    }

    func testFsStatListAndDelete() throws {
        let channel = FakeRpcChannel()
        channel.fsEntries = [
            (name: "mios", isDir: true, tag: 1, size: 0),
            (name: "stage.tmp", isDir: false, tag: 2, size: 65_536),
            (name: "sys.bin", isDir: false, tag: 0, size: 1024),
            (name: "theme.ntm", isDir: false, tag: 3, size: 892_132),
        ]
        channel.fsReclaimed = 65_536
        channel.fsReclaimedFiles = 1
        let client = MthClient(channel: channel)

        let stat = try client.fsStat(enforce: false)
        XCTAssertEqual(stat?.totalBytes, 4_194_304)
        XCTAssertEqual(stat?.freeBytes, 1_048_576)
        XCTAssertEqual(stat?.usedBytes, 3_145_728)
        XCTAssertEqual(stat?.blockSize, 4096)
        XCTAssertEqual(stat?.miosFiles, 2)
        XCTAssertEqual(stat?.orphanFiles, 1)
        XCTAssertEqual(stat?.reclaimedBytes, 0)

        let cleaned = try client.fsStat(enforce: true)
        XCTAssertEqual(cleaned?.reclaimedBytes, 65_536)
        XCTAssertEqual(cleaned?.reclaimedFiles, 1)

        let entries = try client.listFsDir("/data/mios")
        XCTAssertEqual(entries.map(\.name), ["mios", "stage.tmp", "sys.bin", "theme.ntm"])
        XCTAssertTrue(entries[0].isDir)
        XCTAssertEqual(entries[0].fullPath, "/data/mios/mios")
        XCTAssertTrue(entries[2].isSystemProtected)
        XCTAssertFalse(entries[1].isSystemProtected)

        let freed = try client.deleteFsEntry("/data/mios/stage.tmp")
        XCTAssertEqual(freed, 4096)
        XCTAssertEqual(channel.fsDeletedPaths, ["/data/mios/stage.tmp"])
        XCTAssertThrowsError(try client.deleteFsEntry("/data/mios"))
        XCTAssertThrowsError(try client.deleteFsEntry("/etc/passwd"))
    }

    func testFsStatUnsupportedReturnsNil() throws {
        let channel = FakeRpcChannel()
        channel.fsStatus = 1
        let client = MthClient(channel: channel)
        XCTAssertNil(try client.fsStat(enforce: false))
        XCTAssertThrowsError(try client.fsStat(enforce: true))
    }

    func testQuerySmartRangeParsesPayload() throws {
        let channel = FakeRpcChannel()
        channel.rangeCapacityDah = 570
        channel.rangeState = 2
        channel.rangeFlags = 1 | 2 | 8 | 16
        let client = MthClient(channel: channel)
        let st = try client.querySmartRange()
        XCTAssertEqual(st?.capacityDah, 570)
        XCTAssertEqual(st?.state, 2)
        XCTAssertEqual(st?.flags, 1 | 2 | 8 | 16)
        XCTAssertEqual(st?.qEff01mAh, 4600)
        XCTAssertEqual(st?.cEffDah, 560)
        XCTAssertEqual(st?.fullRangeDkm, 620)
        XCTAssertEqual(st?.dispRangeDkm, 580)
        XCTAssertEqual(st?.targetRangeDkm, 600)
        XCTAssertEqual(st?.stockRangeDkm, 520)
        XCTAssertEqual(st?.learnedMaturityDkm, 350)
        XCTAssertEqual(st?.ambientTempC, -5)
        XCTAssertEqual(st?.lifetimeKm, 1234)
        XCTAssertEqual(st?.liveVoltCv, 5120)
        XCTAssertEqual(st?.reservePctX4, 25)
        XCTAssertEqual(st?.coldWeightPct, 30)
        XCTAssertEqual(st?.seq, 42)
        XCTAssertTrue(st?.isEnabled == true)
        XCTAssertTrue(st?.isProxyPv == true)
        XCTAssertTrue(st?.isTempValid == true)
        XCTAssertTrue(st?.isLiveVoltOk == false)
        XCTAssertTrue(st?.isLiveCurrOk == true)
        XCTAssertTrue(st?.isCharging == true)
        XCTAssertEqual(channel.calls, [MthClient.Op.rangeGet.rawValue])
    }

    func testQuerySmartRangeUnsupportedFirmwareReturnsNil() throws {
        let channel = FakeRpcChannel()
        channel.rangeStatus = 1
        let client = MthClient(channel: channel)
        XCTAssertNil(try client.querySmartRange())
    }

    func testConfigureSmartRangeValidationAndRequest() throws {
        let channel = FakeRpcChannel()
        let client = MthClient(channel: channel)
        XCTAssertThrowsError(try client.configureSmartRange(capacityDah: 99))
        XCTAssertThrowsError(try client.configureSmartRange(capacityDah: 2501))
        XCTAssertTrue(channel.calls.isEmpty)
        let st = try client.configureSmartRange(capacityDah: 570, resetLearning: true)
        XCTAssertEqual(channel.lastRangeSetSlot, 1)
        XCTAssertEqual(channel.lastRangeSetOffset, 570)
        XCTAssertEqual(st.capacityDah, 570)
        XCTAssertTrue(st.isEnabled)
        XCTAssertEqual(channel.calls, [MthClient.Op.rangeSet.rawValue])
    }

    func testDisableSmartRangeSendsZeroCapacity() throws {
        let channel = FakeRpcChannel()
        let client = MthClient(channel: channel)
        let st = try client.configureSmartRange(capacityDah: 0)
        XCTAssertEqual(channel.lastRangeSetSlot, 0)
        XCTAssertEqual(channel.lastRangeSetOffset, 0)
        XCTAssertEqual(st.capacityDah, 0)
        XCTAssertFalse(st.isEnabled)
    }

    func testConfigureSmartRangeUnsupportedFirmwareError() throws {
        let channel = FakeRpcChannel()
        channel.rangeStatus = 1
        let client = MthClient(channel: channel)
        XCTAssertThrowsError(try client.configureSmartRange(capacityDah: 570)) { error in
            XCTAssertTrue(error.localizedDescription.contains("智能续航"))
        }
    }

    func testSmartRangeOpcodesUseFlashTimeout() {
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.rangeGet.rawValue))
        XCTAssertTrue(MthHeader.isFlashOp(MthClient.Op.rangeSet.rawValue))
    }

    func testSelectAndDelete() throws {
        let channel = FakeRpcChannel()
        let client = MthClient(channel: channel)
        let result = try client.select(slot: 5, expectedSeq: 77, expectedCrc: 0x1234, enforceIdentity: true)
        XCTAssertEqual(result.activeSlot, 5)
        try client.delete(slot: 5, expectedSeq: 77, expectedCrc: 0x1234, enforceIdentity: true)
        XCTAssertEqual(Array(channel.calls.suffix(2)), [MthClient.Op.select.rawValue, MthClient.Op.delete.rawValue])
    }
}
