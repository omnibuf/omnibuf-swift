@testable import OmniBuf
import OmniBufProtobuf
import SwiftProtobuf
import Testing

@Suite("OmniBuf Budgets, OpaqueWire & Tier 2/3 Tests")
struct BudgetAndTiersTests {
    @Test("Tier 3 OmniBufStruct replace vs merge semantics")
    func testStructReplaceVsMerge() throws {
        struct Simple: OmniBufStruct, Equatable {
            var id: UInt32 = 0
            var tags: [String] = []
            static let omniBufSchema = OmniBufStructSchema<Self>(
                typeName: "Simple",
                fields: [
                    Field.uint32(1, "id", \.id),
                    Field.stringArray(2, "tags", \.tags),
                ]
            )
        }
        let pkt1 = try Simple(id: 7, tags: ["a"]).encodeOmniBuf()
        let pkt2 = try Simple(id: 0, tags: ["b"]).encodeOmniBuf()

        var merged = try Simple.decoded(from: pkt1)
        try merged.mergeOmniBuf(from: pkt2)
        #expect(merged.id == 7)
        #expect(merged.tags == ["a", "b"])

        var replaced = merged
        try replaced.decodeOmniBuf(from: pkt2)
        #expect(replaced.id == 0)
        #expect(replaced.tags == ["b"])
    }

    @Test("DecodeOptions clamps negative limits and DecodeBudget rejects negative/overflowing values")
    func testDecodeBudgetSafety() throws {
        let opts = DecodeOptions(
            maxMessageBytes: -10,
            maxElements: -5,
            maxAllocBytes: -100,
            maxDepth: -3
        )
        #expect(opts.maxMessageBytes == 0)
        #expect(opts.maxElements == 0)
        #expect(opts.maxAllocBytes == 0)
        #expect(opts.maxDepth == 0)

        var budget = DecodeBudget(options: .default)
        #expect(throws: OmniBufError.self) { try budget.addElements(-1) }
        #expect(throws: OmniBufError.self) { try budget.addAlloc(-1) }
        #expect(throws: OmniBufError.self) { try budget.addAlloc(count: -1, elementBytes: 8) }
        #expect(throws: OmniBufError.self) { try budget.addAlloc(count: 8, elementBytes: -1) }
        #expect(throws: OmniBufError.self) { try budget.addAlloc(count: Int.max, elementBytes: 32) }
    }

    @Test("OpaqueWire splices sub-ranges and supports field numbers >= 64 and > 65535")
    func testOpaqueWireSubRangeAndHighFields() throws {
        // Build a child payload with field #1 = 10, field #70 = 700, field #100_000 = 999
        var childWriter = OmniBufWriter()
        childWriter.appendTag(fieldNumber: 1, wireType: WireType.wireUint)
        childWriter.appendVarint(10)
        childWriter.appendTag(fieldNumber: 70, wireType: WireType.wireUint)
        childWriter.appendVarint(700)
        childWriter.appendTag(fieldNumber: 100_000, wireType: WireType.wireUint)
        childWriter.appendVarint(999)
        let childBytes = childWriter.toBytes()

        // Embed childBytes inside a larger parent buffer with surrounding sentinel bytes
        let parent: [UInt8] = [0xFF, 0xFE, 0xFD] + childBytes + [0xFC, 0xFB]
        let offset = 3
        let length = childBytes.count

        // Splice dirty field #70 (replace), field #100_000 (replace), and field #200_000 (append new)
        var dst: [UInt8] = []
        try OpaqueWire.trySpliceFields(
            into: &dst,
            raw: parent,
            offset: offset,
            length: length,
            dirtyMask: 0,
            dirtyHigh: [70, 100_000, 200_000],
            maxField: 200_000
        ) { w, fnum in
            w.appendTag(fieldNumber: fnum, wireType: WireType.wireUint)
            switch fnum {
            case 70: w.appendVarint(701)
            case 100_000: w.appendVarint(1000)
            case 200_000: w.appendVarint(2000)
            default: break
            }
        }

        let decoded = try decodeBlind(dst)
        #expect(decoded["field_1"] == .uint(10))
        #expect(decoded["field_70"] == .uint(701))
        #expect(decoded["field_100000"] == .uint(1000))
        #expect(decoded["field_200000"] == .uint(2000))
        #expect(decoded.count == 4)
    }

    @Test("Pre-allocation budget checks reject oversized strings and bytes before validation or allocation")
    func testPreAllocationBudgetChecks() throws {
        // Construct a WireString payload with INVALID UTF-8 (0xFF bytes) whose length (64) exceeds maxAllocBytes (16).
        // Because budget.addAlloc(slice.count) runs BEFORE makeValidatedString, we must get
        // allocationLimitExceeded rather than a UTF-8 parse error.
        let badPayload = [UInt8](repeating: 0xFF, count: 64)
        var wStr = OmniBufWriter()
        wStr.appendTag(fieldNumber: 1, wireType: WireType.wireString)
        wStr.appendBytes(badPayload)
        let strPacket = wStr.toBytes()

        var wBytes = OmniBufWriter()
        wBytes.appendTag(fieldNumber: 2, wireType: WireType.wireBytes)
        wBytes.appendBytes(badPayload)
        let bytesPacket = wBytes.toBytes()

        // 1. Direct OmniBufReader.readString(budget:) / readBytes(budget:)
        var rawStr = OmniBufWriter()
        rawStr.appendBytes(badPayload)
        let rawStrBytes = rawStr.toBytes()
        do {
            try rawStrBytes.withUnsafeBufferPointer { buf in
                var r = OmniBufReader(buf)
                var budget = DecodeBudget(options: DecodeOptions(maxAllocBytes: 16))
                _ = try r.readString(budget: &budget)
            }
            Issue.record("expected allocationLimitExceeded from readString(budget:)")
        } catch OmniBufError.allocationLimitExceeded {
            // Expected: failed before UTF-8 validation and String allocation
        }

        do {
            try rawStrBytes.withUnsafeBufferPointer { buf in
                var r = OmniBufReader(buf)
                var budget = DecodeBudget(options: DecodeOptions(maxAllocBytes: 16))
                _ = try r.readBytes(budget: &budget)
            }
            Issue.record("expected allocationLimitExceeded from readBytes(budget:)")
        } catch OmniBufError.allocationLimitExceeded {
            // Expected: failed before Array allocation
        }

        // 2. Tier 3 OmniBufStruct
        struct BlobMsg: OmniBufStruct, Equatable {
            var s: String = ""
            var b: [UInt8] = []
            static let omniBufSchema = OmniBufStructSchema<Self>(
                typeName: "BlobMsg",
                fields: [
                    Field.string(1, "s", \.s),
                    Field.bytes(2, "b", \.b),
                ]
            )
        }
        let tightOpts = DecodeOptions(maxAllocBytes: 16)
        do {
            _ = try BlobMsg.decoded(from: strPacket, options: tightOpts)
            Issue.record("expected allocationLimitExceeded in Tier 3 string decode")
        } catch OmniBufError.allocationLimitExceeded {}
        do {
            _ = try BlobMsg.decoded(from: bytesPacket, options: tightOpts)
            Issue.record("expected allocationLimitExceeded in Tier 3 bytes decode")
        } catch OmniBufError.allocationLimitExceeded {}

        // 3. Tier 4 decodeBlind (alloc budget must allow 64B field entry overhead but reject 64B payload)
        let blindOpts = DecodeBlindOptions(decodeOptions: DecodeOptions(maxAllocBytes: 80))
        do {
            _ = try decodeBlind(strPacket, options: blindOpts)
            Issue.record("expected allocationLimitExceeded in blind string decode")
        } catch OmniBufError.allocationLimitExceeded {}
        do {
            _ = try decodeBlind(bytesPacket, options: blindOpts)
            Issue.record("expected allocationLimitExceeded in blind bytes decode")
        } catch OmniBufError.allocationLimitExceeded {}

        // 4. SchemaMeta.decodeSlice (field #1 type_name with invalid UTF-8 exceeding budget)
        do {
            try strPacket.withUnsafeBufferPointer { buf in
                var budget = DecodeBudget(options: DecodeOptions(maxAllocBytes: 16))
                _ = try SchemaMeta.decodeSlice(buf, depth: 1, budget: &budget)
            }
            Issue.record("expected allocationLimitExceeded in SchemaMeta.decodeSlice")
        } catch OmniBufError.allocationLimitExceeded {}

        // 5. Tier 2 OmniBufProtobuf (Google_Protobuf_StringValue has string field #1)
        do {
            _ = try OmniBufProtobuf.decode(Google_Protobuf_StringValue.self, from: strPacket, options: tightOpts)
            Issue.record("expected allocationLimitExceeded in Tier 2 string decode")
        } catch OmniBufError.allocationLimitExceeded {}
    }

    @Test("Tier 2 OmniBufVisitor encodes nested SwiftProtobuf messages with shared buffer")
    func testTier2SharedWriterRoundTrip() throws {
        var list = Google_Protobuf_ListValue()
        var v1 = Google_Protobuf_Value()
        v1.stringValue = "alpha"
        var v2 = Google_Protobuf_Value()
        v2.numberValue = 42.5
        var nested = Google_Protobuf_Struct()
        nested.fields["flag"] = Google_Protobuf_Value.with { $0.boolValue = true }
        var v3 = Google_Protobuf_Value()
        v3.structValue = nested
        list.values = [v1, v2, v3]

        let encoded = try OmniBufProtobuf.encode(list)
        let decoded = try OmniBufProtobuf.decode(Google_Protobuf_ListValue.self, from: encoded)
        #expect(decoded == list)
    }

    @Test("Tier 3 OmniBufStruct and cross-tier composition enforce encoding nesting depth limit")
    func testTier3AndCrossTierEncodingDepthLimit() throws {
        struct DepthNode: OmniBufStruct, Equatable {
            var id: UInt32 = 0
            var next: Indirect<DepthNode>? = nil
            var tags: [String] = []
            var nums: [UInt32] = []
            var items: [DepthNode] = []
            var labels: [String: UInt64] = [:]

            static let omniBufSchema = OmniBufStructSchema<Self>(
                typeName: "DepthNode",
                fields: [
                    Field.uint32(1, "id", \.id),
                    Field.indirectMessage(2, "next", \.next),
                    Field.stringArray(3, "tags", \.tags),
                    Field.uint32Array(4, "nums", \.nums),
                    Field.messageArray(5, "items", \.items),
                    Field.mapStringUint64(6, "labels", \.labels),
                ]
            )
        }

        func makeChain(nestingHops: Int, leaf: DepthNode = DepthNode(id: 1)) -> DepthNode {
            var cur = leaf
            for i in 0..<nestingHops {
                cur = DepthNode(id: UInt32(i + 2), next: Indirect(cur))
            }
            return cur
        }

        // 32 nested sub-message hops (leaf at depth 32) succeeds and round-trips.
        let okChain = makeChain(nestingHops: WireType.maxNestingDepth)
        let okBytes = try okChain.encodeOmniBuf()
        #expect(try DepthNode.decoded(from: okBytes) == okChain)

        // 33 nested sub-message hops (leaf at depth 33) fails with depthLimitExceeded.
        let deepChain = makeChain(nestingHops: WireType.maxNestingDepth + 1)
        do {
            _ = try deepChain.encodeOmniBuf()
            Issue.record("expected depthLimitExceeded for 33-hop Tier 3 indirectMessage chain")
        } catch OmniBufError.depthLimitExceeded(let depth) {
            #expect(depth == WireType.maxNestingDepth + 1)
        }

        // Scalar arrays and maps at depth 31 (container at depth 32) succeed; at depth 32 (container at depth 33) fail.
        let okTags = makeChain(nestingHops: WireType.maxNestingDepth - 1, leaf: DepthNode(id: 1, tags: ["a"]))
        #expect(try DepthNode.decoded(from: try okTags.encodeOmniBuf()) == okTags)
        let badTags = makeChain(nestingHops: WireType.maxNestingDepth, leaf: DepthNode(id: 1, tags: ["a"]))
        do {
            _ = try badTags.encodeOmniBuf()
            Issue.record("expected depthLimitExceeded for stringArray at depth 32")
        } catch OmniBufError.depthLimitExceeded(let depth) {
            #expect(depth == WireType.maxNestingDepth + 1)
        }

        let okNums = makeChain(nestingHops: WireType.maxNestingDepth - 1, leaf: DepthNode(id: 1, nums: [7]))
        #expect(try DepthNode.decoded(from: try okNums.encodeOmniBuf()) == okNums)
        let badNums = makeChain(nestingHops: WireType.maxNestingDepth, leaf: DepthNode(id: 1, nums: [7]))
        do {
            _ = try badNums.encodeOmniBuf()
            Issue.record("expected depthLimitExceeded for uint32Array at depth 32")
        } catch OmniBufError.depthLimitExceeded(let depth) {
            #expect(depth == WireType.maxNestingDepth + 1)
        }

        let okMap = makeChain(nestingHops: WireType.maxNestingDepth - 1, leaf: DepthNode(id: 1, labels: ["k": 9]))
        #expect(try DepthNode.decoded(from: try okMap.encodeOmniBuf()) == okMap)
        let badMap = makeChain(nestingHops: WireType.maxNestingDepth, leaf: DepthNode(id: 1, labels: ["k": 9]))
        do {
            _ = try badMap.encodeOmniBuf()
            Issue.record("expected depthLimitExceeded for mapStringUint64 at depth 32")
        } catch OmniBufError.depthLimitExceeded(let depth) {
            #expect(depth == WireType.maxNestingDepth + 1)
        }

        // Non-empty messageArray adds +2 depth (+1 array, +1 element): succeeds at 30 hops, fails at 31 hops.
        let okMsgArr = makeChain(nestingHops: WireType.maxNestingDepth - 2, leaf: DepthNode(id: 1, items: [DepthNode(id: 99)]))
        #expect(try DepthNode.decoded(from: try okMsgArr.encodeOmniBuf()) == okMsgArr)
        let badMsgArr = makeChain(nestingHops: WireType.maxNestingDepth - 1, leaf: DepthNode(id: 1, items: [DepthNode(id: 99)]))
        do {
            _ = try badMsgArr.encodeOmniBuf()
            Issue.record("expected depthLimitExceeded for messageArray element at depth 33")
        } catch OmniBufError.depthLimitExceeded(let depth) {
            #expect(depth == WireType.maxNestingDepth + 1)
        }

        // Empty omitEmpty=false containers still emit wire tags at depth + 1, so depth 32 must reject.
        struct AlwaysEmitLeaf: OmniBufStruct, Equatable {
            var items: [DepthNode] = []
            var labels: [String: UInt64] = [:]

            static let omniBufSchema = OmniBufStructSchema<Self>(
                typeName: "AlwaysEmitLeaf",
                fields: [
                    Field.messageArray(1, "items", \.items, omitEmpty: false),
                    Field.mapStringUint64(2, "labels", \.labels, omitEmpty: false),
                ]
            )
        }
        var leafWriter = OmniBufWriter()
        try AlwaysEmitLeaf().encodeOmniBufBody(into: &leafWriter, options: .default, depth: WireType.maxNestingDepth - 1)
        do {
            var failWriter = OmniBufWriter()
            try AlwaysEmitLeaf().encodeOmniBufBody(into: &failWriter, options: .default, depth: WireType.maxNestingDepth)
            Issue.record("expected depthLimitExceeded for omitEmpty=false empty array/map at depth 32")
        } catch OmniBufError.depthLimitExceeded(let depth) {
            #expect(depth == WireType.maxNestingDepth + 1)
        }

        // Cross-tier composition: Tier 3 Field.message wrapping a custom OmniBufMessage.
        // LegacyMessage implements only encodeOmniBufBody(into:options:) to verify backwards-compatible default forwarding.
        struct LegacyMessage: OmniBufMessage, Equatable {
            var value: UInt32 = 0
            static var omniBufSchemaMeta: SchemaMeta { SchemaMeta(typeName: "LegacyMessage", fields: [1: "value"]) }
            func encodeOmniBufBody(into writer: inout OmniBufWriter, options: EncodeOptions) throws {
                if value != 0 {
                    writer.appendTag(fieldNumber: 1, wireType: WireType.wireUint)
                    writer.appendVarint(UInt64(value))
                }
            }
            mutating func mergeOmniBuf(from data: UnsafeBufferPointer<UInt8>, depth: Int, budget: inout DecodeBudget) throws {}
        }

        struct DepthAwareChild: OmniBufMessage, Equatable {
            var nested: DepthNode? = nil
            static var omniBufSchemaMeta: SchemaMeta { SchemaMeta(typeName: "DepthAwareChild", fields: [1: "nested"]) }
            func encodeOmniBufBody(into writer: inout OmniBufWriter, options: EncodeOptions) throws {
                try encodeOmniBufBody(into: &writer, options: options, depth: 0)
            }
            func encodeOmniBufBody(into writer: inout OmniBufWriter, options: EncodeOptions, depth: Int) throws {
                guard depth <= WireType.maxNestingDepth else {
                    throw OmniBufError.depthLimitExceeded(depth)
                }
                if let sub = nested {
                    let nextDepth = depth &+ 1
                    guard nextDepth <= WireType.maxNestingDepth else {
                        throw OmniBufError.depthLimitExceeded(nextDepth)
                    }
                    writer.appendTag(fieldNumber: 1, wireType: WireType.wireSubMsg)
                    let lenPos = writer.reserveLength2()
                    try sub.encodeOmniBufBody(into: &writer, options: options, depth: nextDepth)
                    writer.backpatchLength2(at: lenPos)
                }
            }
            mutating func mergeOmniBuf(from data: UnsafeBufferPointer<UInt8>, depth: Int, budget: inout DecodeBudget) throws {}
        }

        struct CrossTierWrapper: OmniBufStruct, Equatable {
            var child: DepthAwareChild? = nil
            var legacy: LegacyMessage? = nil
            static let omniBufSchema = OmniBufStructSchema<Self>(
                typeName: "CrossTierWrapper",
                fields: [
                    Field.message(1, "child", \.child),
                    Field.message(2, "legacy", \.legacy),
                ]
            )
        }

        // LegacyMessage default forwarding checks depth > maxNestingDepth.
        var legacyWriter = OmniBufWriter()
        try LegacyMessage(value: 1).encodeOmniBufBody(into: &legacyWriter, options: .default, depth: WireType.maxNestingDepth)
        do {
            var failWriter = OmniBufWriter()
            try LegacyMessage(value: 1).encodeOmniBufBody(into: &failWriter, options: .default, depth: WireType.maxNestingDepth + 1)
            Issue.record("expected depthLimitExceeded from default encodeOmniBufBody(into:options:depth:)")
        } catch OmniBufError.depthLimitExceeded(let depth) {
            #expect(depth == WireType.maxNestingDepth + 1)
        }

        // CrossTierWrapper (depth 0) -> DepthAwareChild (depth 1) -> DepthNode chain:
        // 30 hops inside DepthNode puts leaf at depth 1 + 1 + 30 = 32 (allowed); 31 hops puts leaf at depth 33 (rejected).
        let okCross = CrossTierWrapper(child: DepthAwareChild(nested: makeChain(nestingHops: WireType.maxNestingDepth - 2)))
        _ = try okCross.encodeOmniBuf()

        let badCross = CrossTierWrapper(child: DepthAwareChild(nested: makeChain(nestingHops: WireType.maxNestingDepth - 1)))
        do {
            _ = try badCross.encodeOmniBuf()
            Issue.record("expected depthLimitExceeded across cross-tier OmniBufMessage composition")
        } catch OmniBufError.depthLimitExceeded(let depth) {
            #expect(depth == WireType.maxNestingDepth + 1)
        }
    }

    @Test("OpaqueWire.locateOneofSubMsgRange validates Field #0 SchemaMeta")
    func testOpaqueWireLocateOneofSubMsgRangeValidatesField0() {
        let candidates: [(fieldNumber: UInt32, expectedWireType: UInt8)] = [
            (2, WireType.wireUint),
            (3, WireType.wireSubMsg),
        ]

        // Sub-message payload: field #1 = 42
        var subWriter = OmniBufWriter()
        subWriter.appendTag(fieldNumber: 1, wireType: WireType.wireUint)
        subWriter.appendVarint(42)
        let subBytes = subWriter.toBytes()

        func appendOneofBranch(to w: inout OmniBufWriter) {
            w.appendTag(fieldNumber: 3, wireType: WireType.wireSubMsg)
            w.appendVarint(UInt64(subBytes.count))
            w.appendRaw(subBytes)
        }

        // 1. Valid Field #0 followed by valid oneof sub-message branch returns the exact range.
        var validW = OmniBufWriter()
        SchemaMeta(typeName: "Holder", fields: [2: "num", 3: "sub"]).appendField0(to: &validW)
        appendOneofBranch(to: &validW)
        let validPacket = validW.toBytes()
        let validRange = validPacket.withUnsafeBufferPointer { buf in
            OpaqueWire.locateOneofSubMsgRange(in: buf, fieldNumber: 3, candidates: candidates)
        }
        #expect(validRange != nil)
        if let loc = validRange {
            #expect(!loc.multiple)
            #expect(Array(validPacket[loc.start..<loc.end]) == subBytes)
        }

        // 2. Corrupt Field #0 with non-WireSubMsg wire type must be rejected.
        var wrongWTW = OmniBufWriter()
        wrongWTW.appendTag(fieldNumber: 0, wireType: WireType.wireUint)
        wrongWTW.appendVarint(1)
        appendOneofBranch(to: &wrongWTW)
        let wrongWTPacket = wrongWTW.toBytes()
        let wrongWTRange = wrongWTPacket.withUnsafeBufferPointer { buf in
            OpaqueWire.locateOneofSubMsgRange(in: buf, fieldNumber: 3, candidates: candidates)
        }
        #expect(wrongWTRange == nil)

        // 3. Corrupt Field #0 with WireSubMsg containing invalid UTF-8 in SchemaMeta.type_name must be rejected.
        var badMetaBody = OmniBufWriter()
        badMetaBody.appendTag(fieldNumber: 1, wireType: WireType.wireString)
        badMetaBody.appendBytes([0xFF, 0xFE])
        let badMetaBytes = badMetaBody.toBytes()

        var badF0FirstW = OmniBufWriter()
        badF0FirstW.appendTag(fieldNumber: 0, wireType: WireType.wireSubMsg)
        badF0FirstW.appendVarint(UInt64(badMetaBytes.count))
        badF0FirstW.appendRaw(badMetaBytes)
        appendOneofBranch(to: &badF0FirstW)
        let badF0FirstPacket = badF0FirstW.toBytes()
        let badF0FirstRange = badF0FirstPacket.withUnsafeBufferPointer { buf in
            OpaqueWire.locateOneofSubMsgRange(in: buf, fieldNumber: 3, candidates: candidates)
        }
        #expect(badF0FirstRange == nil)

        // 4. Corrupt Field #0 trailing after a valid oneof sub-message branch must also be rejected.
        var badF0AfterW = OmniBufWriter()
        appendOneofBranch(to: &badF0AfterW)
        badF0AfterW.appendTag(fieldNumber: 0, wireType: WireType.wireSubMsg)
        badF0AfterW.appendVarint(UInt64(badMetaBytes.count))
        badF0AfterW.appendRaw(badMetaBytes)
        let badF0AfterPacket = badF0AfterW.toBytes()
        let badF0AfterRange = badF0AfterPacket.withUnsafeBufferPointer { buf in
            OpaqueWire.locateOneofSubMsgRange(in: buf, fieldNumber: 3, candidates: candidates)
        }
        #expect(badF0AfterRange == nil)
    }
}
