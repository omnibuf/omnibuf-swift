import Foundation
import OmniBuf
import OmniBufCodeGen
import SwiftProtobuf
import SwiftProtobufPluginLibrary
import Testing

@Suite("OmniBufCodeGen Tests")
struct CodeGenTests {
    @Test("Output file name replaces .proto suffix with .omnibuf.swift")
    func testOutputFileName() {
        let generator = OmniBufCodeGenerator()
        #expect(generator.outputFileName(for: "omnibuf/bench/peer.proto") == "omnibuf/bench/peer.omnibuf.swift")
        #expect(generator.outputFileName(for: "custom_schema") == "custom_schema.omnibuf.swift")
    }

    @Test("Code generator handles recursive messages, nested type qualification, enums, and depth limits")
    func testCodegenRecursiveNestedEnumsAndDepthLimit() throws {
        // Must not falsely advertise proto3_optional
        #expect(OmniBufCodeGenerator.supportedFeatures == [.supportsEditions])

        // Build a synthetic FileDescriptorProto containing:
        // - Top-level enum TopStatus
        // - Self-recursive message TreeNode (singular primary: TreeNode, repeated children: TreeNode)
        // - Mutually recursive messages MutualA <-> MutualB
        // - Two messages OuterA and OuterB, each with nested message Item and nested enum Status
        var file = Google_Protobuf_FileDescriptorProto()
        file.name = "test_codegen.proto"
        file.package = "test.pkg"
        file.syntax = "proto3"

        file.enumType = [
            Google_Protobuf_EnumDescriptorProto.with {
                $0.name = "TopStatus"
                $0.value = [
                    Google_Protobuf_EnumValueDescriptorProto.with { $0.name = "TOP_STATUS_UNSPECIFIED"; $0.number = 0 },
                    Google_Protobuf_EnumValueDescriptorProto.with { $0.name = "TOP_STATUS_OK"; $0.number = 1 },
                ]
            },
        ]

        let treeNode = Google_Protobuf_DescriptorProto.with {
            $0.name = "TreeNode"
            $0.field = [
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "id"; $0.jsonName = "id"; $0.number = 1; $0.label = .optional; $0.type = .uint32
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "primary"; $0.jsonName = "primary"; $0.number = 2; $0.label = .optional; $0.type = .message; $0.typeName = ".test.pkg.TreeNode"
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "children"; $0.jsonName = "children"; $0.number = 3; $0.label = .repeated; $0.type = .message; $0.typeName = ".test.pkg.TreeNode"
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "status"; $0.jsonName = "status"; $0.number = 4; $0.label = .optional; $0.type = .enum; $0.typeName = ".test.pkg.TopStatus"
                },
            ]
        }

        let mutualA = Google_Protobuf_DescriptorProto.with {
            $0.name = "MutualA"
            $0.field = [
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "b"; $0.jsonName = "b"; $0.number = 1; $0.label = .optional; $0.type = .message; $0.typeName = ".test.pkg.MutualB"
                },
            ]
        }
        let mutualB = Google_Protobuf_DescriptorProto.with {
            $0.name = "MutualB"
            $0.field = [
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "a"; $0.jsonName = "a"; $0.number = 1; $0.label = .optional; $0.type = .message; $0.typeName = ".test.pkg.MutualA"
                },
            ]
        }

        func makeOuter(_ outerName: String) -> Google_Protobuf_DescriptorProto {
            Google_Protobuf_DescriptorProto.with {
                $0.name = outerName
                $0.nestedType = [
                    Google_Protobuf_DescriptorProto.with {
                        $0.name = "Item"
                        $0.field = [
                            Google_Protobuf_FieldDescriptorProto.with {
                                $0.name = "val"; $0.jsonName = "val"; $0.number = 1; $0.label = .optional; $0.type = .uint32
                            },
                        ]
                    },
                ]
                $0.enumType = [
                    Google_Protobuf_EnumDescriptorProto.with {
                        $0.name = "Status"
                        $0.value = [
                            Google_Protobuf_EnumValueDescriptorProto.with { $0.name = "STATUS_UNSPECIFIED"; $0.number = 0 },
                            Google_Protobuf_EnumValueDescriptorProto.with { $0.name = "STATUS_ACTIVE"; $0.number = 1 },
                        ]
                    },
                ]
                $0.field = [
                    Google_Protobuf_FieldDescriptorProto.with {
                        $0.name = "item"; $0.jsonName = "item"; $0.number = 1; $0.label = .optional; $0.type = .message; $0.typeName = ".test.pkg.\(outerName).Item"
                    },
                    Google_Protobuf_FieldDescriptorProto.with {
                        $0.name = "status"; $0.jsonName = "status"; $0.number = 2; $0.label = .optional; $0.type = .enum; $0.typeName = ".test.pkg.\(outerName).Status"
                    },
                ]
            }
        }

        file.messageType = [treeNode, mutualA, mutualB, makeOuter("OuterA"), makeOuter("OuterB")]

        let descriptorSet = DescriptorSet(protos: [file])
        let generator = OmniBufCodeGenerator()
        let outputs = try generator.generate(files: descriptorSet.files)

        guard outputs.count == 1 else {
            Issue.record("expected 1 generated file, got \(outputs.count)")
            return
        }
        #expect(outputs[0].fileName == "test_codegen.omnibuf.swift")

        let code = outputs[0].contents
        // Self-recursive singular field uses Indirect<TreeNode>?, repeated stays [TreeNode]
        #expect(code.contains("public var primary: Indirect<TreeNode>?"))
        #expect(code.contains("public var children: [TreeNode]"))
        // Mutually recursive singular fields use Indirect<MutualB>? and Indirect<MutualA>?
        #expect(code.contains("public var b: Indirect<MutualB>?"))
        #expect(code.contains("public var a: Indirect<MutualA>?"))
        // Non-cyclic nested singular message fields stay plain Optional, qualified with parent name
        #expect(code.contains("public struct OuterA_Item:"))
        #expect(code.contains("public struct OuterB_Item:"))
        #expect(code.contains("public var item: OuterA_Item?"))
        #expect(code.contains("public var item: OuterB_Item?"))
        // Nested enums are qualified and enum fields use generated enum types
        #expect(code.contains("public enum OuterA_Status: Int32"))
        #expect(code.contains("public enum OuterB_Status: Int32"))
        #expect(code.contains("public var status: TopStatus"))
        #expect(code.contains("public var status: OuterA_Status"))
        #expect(code.contains("public var status: OuterB_Status"))
        // Encoding enforces WireType.maxNestingDepth and does not call estimatedOmniBufSize inside encodeOmniBufBodyFast
        #expect(code.contains("guard depth <= WireType.maxNestingDepth"))
        #expect(code.contains("public func encodeOmniBufBody(into writer: inout OmniBufWriter, options: EncodeOptions, depth: Int) throws"))
        #expect(!code.contains("sub.estimatedOmniBufSize"))
        #expect(!code.contains("elem.estimatedOmniBufSize"))
        // Recursive messages emit buildInstanceSchemaMeta(depth:maxDepth:)
        #expect(code.contains("public func buildInstanceSchemaMeta(depth: Int, maxDepth: Int) -> SchemaMeta"))
        // Pre-allocation budget checks & SchemaMeta.validateSlice with budget
        #expect(code.contains("try SchemaMeta.validateSlice(slice, depth: depth &+ 1, budget: &budget)"))
    }

    @Test("Generated recursive Tier 1 messages emit deep Field #0 names and enforce cross-tier depth limits")
    func testGeneratedRecursiveSchemaMetaAndDepthLimits() throws {
        var file = Google_Protobuf_FileDescriptorProto()
        file.name = "recursive_meta.proto"
        file.package = "test.rec"
        file.syntax = "proto3"

        let mapEntry = Google_Protobuf_DescriptorProto.with {
            $0.name = "ByKeyEntry"
            $0.options = Google_Protobuf_MessageOptions.with { $0.mapEntry = true }
            $0.field = [
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "key"; $0.jsonName = "key"; $0.number = 1; $0.label = .optional; $0.type = .string
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "value"; $0.jsonName = "value"; $0.number = 2; $0.label = .optional; $0.type = .message; $0.typeName = ".test.rec.TreeNode"
                },
            ]
        }

        let treeNode = Google_Protobuf_DescriptorProto.with {
            $0.name = "TreeNode"
            $0.nestedType = [mapEntry]
            $0.field = [
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "id"; $0.jsonName = "id"; $0.number = 1; $0.label = .optional; $0.type = .uint32
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "primary"; $0.jsonName = "primary"; $0.number = 2; $0.label = .optional; $0.type = .message; $0.typeName = ".test.rec.TreeNode"
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "children"; $0.jsonName = "children"; $0.number = 3; $0.label = .repeated; $0.type = .message; $0.typeName = ".test.rec.TreeNode"
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "by_key"; $0.jsonName = "byKey"; $0.number = 4; $0.label = .repeated; $0.type = .message; $0.typeName = ".test.rec.TreeNode.ByKeyEntry"
                },
            ]
        }

        let mutualA = Google_Protobuf_DescriptorProto.with {
            $0.name = "MutualA"
            $0.field = [
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "label"; $0.jsonName = "label"; $0.number = 1; $0.label = .optional; $0.type = .string
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "b"; $0.jsonName = "b"; $0.number = 2; $0.label = .optional; $0.type = .message; $0.typeName = ".test.rec.MutualB"
                },
            ]
        }

        let mutualB = Google_Protobuf_DescriptorProto.with {
            $0.name = "MutualB"
            $0.field = [
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "label"; $0.jsonName = "label"; $0.number = 1; $0.label = .optional; $0.type = .string
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "a"; $0.jsonName = "a"; $0.number = 2; $0.label = .optional; $0.type = .message; $0.typeName = ".test.rec.MutualA"
                },
            ]
        }

        let treeWrapper = Google_Protobuf_DescriptorProto.with {
            $0.name = "TreeWrapper"
            $0.field = [
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "root"; $0.jsonName = "root"; $0.number = 1; $0.label = .optional; $0.type = .message; $0.typeName = ".test.rec.TreeNode"
                },
            ]
        }

        let recursiveOneof = Google_Protobuf_DescriptorProto.with {
            $0.name = "RecursiveOneof"
            $0.oneofDecl = [Google_Protobuf_OneofDescriptorProto.with { $0.name = "node" }]
            $0.field = [
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "branch"; $0.jsonName = "branch"; $0.number = 1; $0.label = .optional; $0.type = .message; $0.typeName = ".test.rec.RecursiveOneof"; $0.oneofIndex = 0
                },
                Google_Protobuf_FieldDescriptorProto.with {
                    $0.name = "leaf"; $0.jsonName = "leaf"; $0.number = 2; $0.label = .optional; $0.type = .uint32; $0.oneofIndex = 0
                },
            ]
        }

        file.messageType = [treeNode, mutualA, mutualB, treeWrapper, recursiveOneof]

        let descriptorSet = DescriptorSet(protos: [file])
        let generator = OmniBufCodeGenerator()
        let outputs = try generator.generate(files: descriptorSet.files)
        #expect(outputs.count == 1)

        let driver = """
            import Foundation
            import OmniBuf

            func check(_ cond: Bool, _ msg: String, line: UInt = #line) {
                if !cond {
                    FileHandle.standardError.write(Data("FAIL line \\(line): \\(msg)\\n".utf8))
                    exit(1)
                }
            }

            // 1. Empty recursive message emits zero children (instance-driven, non-exponential).
            let emptyMeta = TreeNode().buildInstanceSchemaMeta(depth: 1, maxDepth: WireType.maxNestingDepth)
            check(emptyMeta.children.isEmpty, "empty TreeNode must emit no children in instance SchemaMeta")

            // 2. Self-recursive TreeNode nested 4 levels deep via primary, children, and by_key preserves names past depth 1.
            let leaf = TreeNode(id: 40)
            let lvl2 = TreeNode(id: 30, primary: Indirect(leaf), children: [TreeNode(id: 31)], byKey: ["k3": TreeNode(id: 32)])
            let lvl1 = TreeNode(id: 20, primary: Indirect(lvl2), children: [TreeNode(id: 21, primary: Indirect(TreeNode(id: 22)))])
            let root = TreeNode(id: 10, primary: Indirect(lvl1), byKey: ["top": TreeNode(id: 11, primary: Indirect(TreeNode(id: 12)))])

            let rootBytes = try root.encodeOmniBuf(options: .selfDescribing)
            let blind = try decodeBlind(rootBytes)
            check(blind["id"] == .uint(10), "depth 0 id missing")
            guard case .object(let b1) = blind["primary"] else {
                check(false, "depth 1 primary missing"); exit(1)
            }
            check(b1["id"] == .uint(20), "depth 1 id missing")
            guard case .object(let b2) = b1["primary"] else {
                check(false, "depth 2 primary missing (truncated past depth 1)"); exit(1)
            }
            check(b2["id"] == .uint(30), "depth 2 id missing")
            guard case .object(let b3) = b2["primary"] else {
                check(false, "depth 3 primary missing"); exit(1)
            }
            check(b3["id"] == .uint(40), "depth 3 id missing")
            if case .array(let arr2) = b2["children"], case .object(let c0) = arr2.first {
                check(c0["id"] == .uint(31), "depth 3 repeated child id missing")
            } else {
                check(false, "depth 2 children array missing")
            }
            if case .object(let mapEntries) = b2["by_key"], case .object(let m0) = mapEntries["k3"] {
                check(m0["id"] == .uint(32), "depth 3 map child id missing")
            } else {
                check(false, "depth 2 by_key map missing")
            }

            // 3. Mutually recursive MutualA <-> MutualB preserves field names across 4 levels.
            let mChain = MutualA(
                label: "a0",
                b: Indirect(MutualB(
                    label: "b1",
                    a: Indirect(MutualA(
                        label: "a2",
                        b: Indirect(MutualB(label: "b3"))
                    ))
                ))
            )
            let mBlind = try decodeBlind(try mChain.encodeOmniBuf(options: .selfDescribing))
            check(mBlind["label"] == .string("a0"), "MutualA depth 0 label missing")
            if case .object(let mb1) = mBlind["b"],
               case .object(let ma2) = mb1["a"],
               case .object(let mb3) = ma2["b"] {
                check(mb1["label"] == .string("b1"), "MutualB depth 1 label missing")
                check(ma2["label"] == .string("a2"), "MutualA depth 2 label missing")
                check(mb3["label"] == .string("b3"), "MutualB depth 3 label missing")
            } else {
                check(false, "MutualA <-> MutualB deep Field #0 names truncated")
            }

            // 4. Non-recursive TreeWrapper holding recursive TreeNode preserves deep names.
            let wrapped = TreeWrapper(root: root)
            let wBlind = try decodeBlind(try wrapped.encodeOmniBuf(options: .selfDescribing))
            if case .object(let wr0) = wBlind["root"],
               case .object(let wr1) = wr0["primary"],
               case .object(let wr2) = wr1["primary"],
               case .object(let wr3) = wr2["primary"] {
                check(wr3["id"] == .uint(40), "TreeWrapper deep id missing")
            } else {
                check(false, "TreeWrapper truncated recursive TreeNode names")
            }

            // 5. Recursive oneof preserves names past depth 1.
            let ro = RecursiveOneof(node: .branch(Indirect(RecursiveOneof(node: .branch(Indirect(RecursiveOneof(node: .leaf(77))))))))
            let roBlind = try decodeBlind(try ro.encodeOmniBuf(options: .selfDescribing))
            if case .object(let r1) = roBlind["branch"],
               case .object(let r2) = r1["branch"] {
                check(r2["leaf"] == .uint(77), "RecursiveOneof depth 2 leaf name missing")
            } else {
                check(false, "RecursiveOneof Field #0 names truncated past depth 1")
            }

            // 6. Deep recursive TreeNode (20 hops, past 16-level SchemaMeta cap) still encodes & blind-decodes cleanly.
            var deep20 = TreeNode(id: 99)
            for i in 0..<20 {
                deep20 = TreeNode(id: UInt32(i + 1), primary: Indirect(deep20))
            }
            let deep20Bytes = try deep20.encodeOmniBuf(options: .selfDescribing)
            _ = try decodeBlind(deep20Bytes)
            check(try TreeNode.decoded(from: deep20Bytes) == deep20, "deep20 round-trip mismatch")

            // 7. Tier 1 depth limit (32 succeeds, 33 fails) and cross-tier Tier 3 -> Tier 1 composition.
            func makeTier1Chain(_ hops: Int) -> TreeNode {
                var node = TreeNode(id: 1)
                for i in 0..<hops {
                    node = TreeNode(id: UInt32(i + 2), primary: Indirect(node))
                }
                return node
            }

            let t1Ok = makeTier1Chain(WireType.maxNestingDepth)
            check(try TreeNode.decoded(from: try t1Ok.encodeOmniBuf()) == t1Ok, "Tier 1 depth 32 must succeed")

            let t1TooDeep = makeTier1Chain(WireType.maxNestingDepth + 1)
            do {
                _ = try t1TooDeep.encodeOmniBuf()
                check(false, "Tier 1 depth 33 must throw depthLimitExceeded")
            } catch OmniBufError.depthLimitExceeded(let d) {
                check(d == WireType.maxNestingDepth + 1, "expected depth 33, got \\(d)")
            }

            struct Tier3Bridge: OmniBufStruct, Equatable {
                var next: Indirect<Tier3Bridge>? = nil
                var tree: TreeNode? = nil
                static let omniBufSchema = OmniBufStructSchema<Self>(
                    typeName: "Tier3Bridge",
                    fields: [
                        Field.indirectMessage(1, "next", \\.next),
                        Field.message(2, "tree", \\.tree),
                    ]
                )
            }

            func makeCrossTier(tier3Hops: Int, tier1Hops: Int) -> Tier3Bridge {
                var cur = Tier3Bridge(tree: makeTier1Chain(tier1Hops))
                for _ in 0..<tier3Hops {
                    cur = Tier3Bridge(next: Indirect(cur))
                }
                return cur
            }

            // 19 Tier 3 hops + 1 Field.message hop + 12 Tier 1 hops = depth 32 (allowed).
            let crossOk = makeCrossTier(tier3Hops: 19, tier1Hops: 12)
            _ = try crossOk.encodeOmniBuf()

            // 19 Tier 3 hops + 1 Field.message hop + 13 Tier 1 hops = depth 33 (rejected).
            let crossTooDeep = makeCrossTier(tier3Hops: 19, tier1Hops: 13)
            do {
                _ = try crossTooDeep.encodeOmniBuf()
                check(false, "cross-tier Tier 3 -> Tier 1 depth 33 must throw depthLimitExceeded")
            } catch OmniBufError.depthLimitExceeded(let d) {
                check(d == WireType.maxNestingDepth + 1, "expected cross-tier depth 33, got \\(d)")
            }
            """

        try EditionsTestHarness.withTempDir { dir in
            try EditionsTestHarness.compileAndRunGeneratedSwift(
                generatedFiles: outputs,
                driverSource: driver,
                in: dir
            )
        }
    }
}
