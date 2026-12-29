import SwiftProtobufPluginLibrary

extension OmniBufCodeGenerator {
    // MARK: - Naming & Cycle Helpers

    func isEditionsFile(_ file: FileDescriptor) -> Bool {
        Self.supportedEditionRange.contains(file.edition)
    }

    func isMessageField(_ field: FieldDescriptor) -> Bool {
        field.type == .message || (isEditionsFile(field.file) && field.type == .group)
    }

    func swiftTypeName(_ descriptor: Descriptor) -> String {
        var parts: [String] = [descriptor.name]
        var cur = descriptor.containingType
        while let parent = cur {
            parts.append(parent.name)
            cur = parent.containingType
        }
        return parts.reversed().joined(separator: "_")
    }

    func swiftEnumName(_ descriptor: EnumDescriptor) -> String {
        var parts: [String] = [descriptor.name]
        var cur = descriptor.containingType
        while let parent = cur {
            parts.append(parent.name)
            cur = parent.containingType
        }
        return parts.reversed().joined(separator: "_")
    }

    func swiftOneofEnumName(_ oneof: OneofDescriptor) -> String {
        "OneOf_\(pascalCase(oneof.name))"
    }

    func isCyclicSingularField(_ field: FieldDescriptor, in owner: Descriptor) -> Bool {
        guard !field.isRepeated && !field.isMap && isMessageField(field),
              let target = field.messageType else {
            return false
        }
        var visited: Set<String> = []
        var stack: [Descriptor] = [target]
        while let cur = stack.popLast() {
            if cur.fullName == owner.fullName {
                return true
            }
            guard visited.insert(cur.fullName).inserted else { continue }
            for f in cur.fields where !f.isRepeated && !f.isMap && isMessageField(f) {
                if let next = f.messageType {
                    stack.append(next)
                }
            }
        }
        return false
    }

    /// Returns true if `msg` or any message type reachable from `msg` through singular, repeated,
    /// map-value, or oneof message fields participates in a cycle.
    func hasReachableMessageCycle(_ msg: Descriptor) -> Bool {
        var state: [String: UInt8] = [:]

        func dfs(_ cur: Descriptor) -> Bool {
            let key = cur.fullName
            if let s = state[key] {
                return s == 1
            }
            state[key] = 1
            for f in cur.fields {
                let target: Descriptor?
                if f.isMap {
                    let vField = f.messageType!.fields[1]
                    target = isMessageField(vField) ? vField.messageType : nil
                } else if isMessageField(f) {
                    target = f.messageType
                } else {
                    target = nil
                }
                if let next = target, dfs(next) {
                    return true
                }
            }
            state[key] = 2
            return false
        }

        return dfs(msg)
    }

    func camelCaseRaw(_ snake: String) -> String {
        let leadingUnderscores = snake.prefix(while: { $0 == "_" })
        let parts = snake.split(separator: "_")
        guard let first = parts.first else {
            return snake.isEmpty ? "_" : snake
        }
        var res = String(leadingUnderscores) + first.lowercased()
        for p in parts.dropFirst() {
            res += p.prefix(1).uppercased() + p.dropFirst().lowercased()
        }
        if let firstChar = res.first, firstChar.isNumber {
            res = "_" + res
        }
        return res
    }

    func camelCase(_ snake: String) -> String {
        escapeKeyword(camelCaseRaw(snake))
    }

    func pascalCase(_ snake: String) -> String {
        let parts = snake.split(separator: "_")
        guard !parts.isEmpty else { return snake }
        return parts.map { part in
            part.prefix(1).uppercased() + part.dropFirst().lowercased()
        }.joined()
    }

    func escapeKeyword(_ name: String) -> String {
        let keywords: Set<String> = [
            "associatedtype", "class", "deinit", "enum", "extension", "fileprivate", "func",
            "import", "init", "inout", "internal", "let", "open", "operator", "private",
            "protocol", "Protocol", "public", "static", "struct", "subscript", "typealias", "var",
            "break", "case", "continue", "default", "defer", "do", "else", "fallthrough",
            "for", "guard", "if", "in", "repeat", "return", "switch", "where", "while",
            "as", "Any", "any", "some", "none", "async", "await", "Type", "catch", "false",
            "is", "nil", "rethrows", "super", "self", "Self", "throw", "throws", "true", "try",
            "precedencegroup", "borrowing", "consuming", "nonisolated", "isolated", "actor",
            "macro", "package", "description",
        ]
        return keywords.contains(name) ? "`\(name)`" : name
    }

    // MARK: - Field Type Mapping

    /// Returns true for standalone singular non-message Editions fields with explicit presence (emitted as Optional).
    func editionPresence(_ field: FieldDescriptor) -> Bool {
        isEditionsFile(field.file)
            && !field.isRepeated
            && !isMessageField(field)
            && field.realContainingOneof == nil
            && field.hasPresence
    }

    func swiftOneofCasePayloadType(_ field: FieldDescriptor, in owner: Descriptor) -> String {
        if isMessageField(field) {
            let base = swiftTypeName(field.messageType!)
            return isCyclicSingularField(field, in: owner) ? "Indirect<\(base)>" : base
        }
        return swiftSingularBaseType(field)
    }

    func swiftFieldType(_ field: FieldDescriptor, in owner: Descriptor) -> String {
        if field.isMap {
            let entry = field.messageType!
            let kType = swiftScalarType(entry.fields[0])
            let vField = entry.fields[1]
            let vType = swiftSingularBaseType(vField)
            return "[\(kType): \(vType)]"
        }
        if field.isRepeated {
            return "[\(swiftSingularBaseType(field))]"
        }
        if isMessageField(field) {
            let base = swiftTypeName(field.messageType!)
            return isCyclicSingularField(field, in: owner) ? "Indirect<\(base)>?" : "\(base)?"
        }
        return swiftSingularBaseType(field) + (editionPresence(field) ? "?" : "")
    }

    func swiftSingularBaseType(_ field: FieldDescriptor) -> String {
        if isMessageField(field) {
            return swiftTypeName(field.messageType!)
        }
        if field.type == .enum {
            return swiftEnumName(field.enumType!)
        }
        return swiftScalarType(field)
    }

    func swiftScalarType(_ field: FieldDescriptor) -> String {
        switch field.type {
        case .uint32, .fixed32: return "UInt32"
        case .uint64, .fixed64: return "UInt64"
        case .int32, .sint32, .sfixed32: return "Int32"
        case .int64, .sint64, .sfixed64: return "Int64"
        case .bool: return "Bool"
        case .float: return "Float"
        case .double: return "Double"
        case .string: return "String"
        case .bytes: return "[UInt8]"
        default: return "Int32"
        }
    }

    func defaultValue(_ field: FieldDescriptor) -> String {
        if editionPresence(field) { return "nil" }
        if field.isMap { return "[:]" }
        if field.isRepeated { return "[]" }
        if isMessageField(field) { return "nil" }
        switch field.type {
        case .enum: return "\(swiftEnumName(field.enumType!))()"
        case .bool: return "false"
        case .string: return "\"\""
        case .bytes: return "[]"
        case .float, .double: return "0"
        default: return "0"
        }
    }

    /// Returns the Swift expression for the resolved default value when a singular scalar or enum field is absent.
    /// Respects explicit `[default = ...]` declarations (including `-0.0`, `inf`, `-inf`, `nan`, escaped strings/bytes)
    /// and resolves absent enum fields without an explicit default to the enum's first declared enumerator.
    func resolvedDefaultExpr(_ field: FieldDescriptor) throws -> String {
        if let rawDefault = field.defaultValue {
            switch field.type {
            case .bool:
                switch rawDefault {
                case "true": return "true"
                case "false": return "false"
                default:
                    throw OmniBufEditionError(
                        "omnibuf: invalid bool default value '\(rawDefault)' (\(field.fullName))"
                    )
                }
            case .int32, .sint32, .sfixed32:
                guard let v = Int32(rawDefault) else {
                    throw OmniBufEditionError(
                        "omnibuf: invalid int32 default value '\(rawDefault)' (\(field.fullName))"
                    )
                }
                return v == Int32.min ? "Int32.min" : "\(v)"
            case .int64, .sint64, .sfixed64:
                guard let v = Int64(rawDefault) else {
                    throw OmniBufEditionError(
                        "omnibuf: invalid int64 default value '\(rawDefault)' (\(field.fullName))"
                    )
                }
                return v == Int64.min ? "Int64.min" : "\(v)"
            case .uint32, .fixed32:
                guard let v = UInt32(rawDefault) else {
                    throw OmniBufEditionError(
                        "omnibuf: invalid uint32 default value '\(rawDefault)' (\(field.fullName))"
                    )
                }
                return "\(v)"
            case .uint64, .fixed64:
                guard let v = UInt64(rawDefault) else {
                    throw OmniBufEditionError(
                        "omnibuf: invalid uint64 default value '\(rawDefault)' (\(field.fullName))"
                    )
                }
                return "\(v)"
            case .float:
                return try swiftFloatLiteral(rawDefault, fieldName: field.fullName)
            case .double:
                return try swiftDoubleLiteral(rawDefault, fieldName: field.fullName)
            case .string:
                return swiftStringLiteral(rawDefault)
            case .bytes:
                let bytes = try unescapeProtoBytes(rawDefault, fieldName: field.fullName)
                return swiftByteArrayLiteral(bytes)
            case .enum:
                guard let enumType = field.enumType else {
                    throw OmniBufEditionError(
                        "omnibuf: missing enum descriptor for default value '\(rawDefault)' (\(field.fullName))"
                    )
                }
                let enumName = swiftEnumName(enumType)
                if let val = enumType.value(named: rawDefault) {
                    return "\(enumName).\(camelCase(val.name))"
                }
                if let num = Int32(rawDefault) {
                    if let val = enumType.value(numbered: num) {
                        return "\(enumName).\(camelCase(val.name))"
                    }
                    return "\(enumName)(rawValue: \(num)) ?? \(enumName)()"
                }
                throw OmniBufEditionError(
                    "omnibuf: invalid enum default value '\(rawDefault)' (\(field.fullName))"
                )
            default:
                throw OmniBufEditionError(
                    "omnibuf: default value '\(rawDefault)' is not supported for field type \(field.type) (\(field.fullName))"
                )
            }
        }

        switch field.type {
        case .enum:
            guard let enumType = field.enumType else { return "0" }
            let enumName = swiftEnumName(enumType)
            if let firstVal = enumType.values.first {
                return "\(enumName).\(camelCase(firstVal.name))"
            }
            return "\(enumName)()"
        case .bool: return "false"
        case .string: return "\"\""
        case .bytes: return "[]"
        case .float, .double: return "0.0"
        default: return "0"
        }
    }

    private func swiftFloatLiteral(_ raw: String, fieldName: String) throws -> String {
        switch raw.lowercased() {
        case "inf", "+inf", "infinity", "+infinity":
            return "Float.infinity"
        case "-inf", "-infinity":
            return "-Float.infinity"
        case "nan", "+nan":
            return "Float.nan"
        case "-nan":
            return "-Float.nan"
        default:
            break
        }
        guard let f = Float(raw) else {
            throw OmniBufEditionError("omnibuf: invalid float default value '\(raw)' (\(fieldName))")
        }
        if f.isNaN {
            return f.sign == .minus ? "-Float.nan" : "Float.nan"
        }
        if f.isInfinite {
            return f.sign == .minus ? "-Float.infinity" : "Float.infinity"
        }
        if f.isZero {
            return f.sign == .minus ? "-0.0" : "0.0"
        }
        return String(f)
    }

    private func swiftDoubleLiteral(_ raw: String, fieldName: String) throws -> String {
        switch raw.lowercased() {
        case "inf", "+inf", "infinity", "+infinity":
            return "Double.infinity"
        case "-inf", "-infinity":
            return "-Double.infinity"
        case "nan", "+nan":
            return "Double.nan"
        case "-nan":
            return "-Double.nan"
        default:
            break
        }
        guard let d = Double(raw) else {
            throw OmniBufEditionError("omnibuf: invalid double default value '\(raw)' (\(fieldName))")
        }
        if d.isNaN {
            return d.sign == .minus ? "-Double.nan" : "Double.nan"
        }
        if d.isInfinite {
            return d.sign == .minus ? "-Double.infinity" : "Double.infinity"
        }
        if d.isZero {
            return d.sign == .minus ? "-0.0" : "0.0"
        }
        return String(d)
    }

    private func swiftStringLiteral(_ s: String) -> String {
        if s.isEmpty {
            return "\"\""
        }
        var out = "\""
        for scalar in s.unicodeScalars {
            switch scalar.value {
            case 0x00: out += "\\0"
            case 0x09: out += "\\t"
            case 0x0A: out += "\\n"
            case 0x0D: out += "\\r"
            case 0x22: out += "\\\""
            case 0x5C: out += "\\\\"
            case 0x01..<0x20, 0x7F, 0x2028, 0x2029:
                out += "\\u{\(String(scalar.value, radix: 16, uppercase: true))}"
            default:
                out.append(String(scalar))
            }
        }
        out += "\""
        return out
    }

    private func hexDigitValue(_ byte: UInt8) -> UInt32? {
        switch byte {
        case 0x30...0x39: return UInt32(byte - 0x30)
        case 0x41...0x46: return UInt32(byte - 0x41 + 10)
        case 0x61...0x66: return UInt32(byte - 0x61 + 10)
        default: return nil
        }
    }

    private func unescapeProtoBytes(_ s: String, fieldName: String) throws -> [UInt8] {
        let utf8 = Array(s.utf8)
        var out: [UInt8] = []
        out.reserveCapacity(utf8.count)
        var i = 0
        while i < utf8.count {
            let b = utf8[i]
            if b != 0x5C {
                out.append(b)
                i += 1
                continue
            }
            i += 1
            guard i < utf8.count else {
                throw OmniBufEditionError("omnibuf: trailing backslash in bytes default (\(fieldName))")
            }
            let esc = utf8[i]
            switch esc {
            case 0x61: out.append(0x07); i += 1
            case 0x62: out.append(0x08); i += 1
            case 0x66: out.append(0x0C); i += 1
            case 0x6E: out.append(0x0A); i += 1
            case 0x72: out.append(0x0D); i += 1
            case 0x74: out.append(0x09); i += 1
            case 0x76: out.append(0x0B); i += 1
            case 0x5C: out.append(0x5C); i += 1
            case 0x27: out.append(0x27); i += 1
            case 0x22: out.append(0x22); i += 1
            case 0x3F: out.append(0x3F); i += 1
            case 0x30...0x37:
                var val = UInt32(esc - 0x30)
                i += 1
                var digits = 1
                while digits < 3 && i < utf8.count && utf8[i] >= 0x30 && utf8[i] <= 0x37 {
                    val = (val << 3) | UInt32(utf8[i] - 0x30)
                    i += 1
                    digits += 1
                }
                out.append(UInt8(truncatingIfNeeded: val))
            case 0x78, 0x58:
                i += 1
                var val: UInt32 = 0
                var digits = 0
                while digits < 2 && i < utf8.count, let h = hexDigitValue(utf8[i]) {
                    val = (val << 4) | h
                    i += 1
                    digits += 1
                }
                guard digits > 0 else {
                    throw OmniBufEditionError("omnibuf: invalid hex escape in bytes default (\(fieldName))")
                }
                out.append(UInt8(truncatingIfNeeded: val))
            default:
                out.append(esc)
                i += 1
            }
        }
        return out
    }

    private func swiftByteArrayLiteral(_ bytes: [UInt8]) -> String {
        if bytes.isEmpty {
            return "[]"
        }
        let hex = bytes.map { b -> String in
            let s = String(b, radix: 16, uppercase: true)
            return b < 16 ? "0x0\(s)" : "0x\(s)"
        }
        return "[" + hex.joined(separator: ", ") + "]"
    }

    func wireTypeExpr(_ field: FieldDescriptor) -> String {
        if isMessageField(field) { return "WireType.wireSubMsg" }
        switch field.type {
        case .uint32, .uint64: return "WireType.wireUint"
        case .int32, .int64, .sint32, .sint64, .enum: return "WireType.wireSint"
        case .bool: return "WireType.wireBoolFalse"
        case .fixed32: return "WireType.wireFixed32"
        case .fixed64: return "WireType.wireFixed64"
        case .sfixed32: return "WireType.wireSfixed32"
        case .sfixed64: return "WireType.wireSfixed64"
        case .float: return "WireType.wireFloat32"
        case .double: return "WireType.wireFloat64"
        case .string: return "WireType.wireString"
        case .bytes: return "WireType.wireBytes"
        default: return "WireType.wireUint"
        }
    }

    func readScalarExpr(_ f: FieldDescriptor, reader: String) -> String {
        switch f.type {
        case .uint32: return "UInt32(truncatingIfNeeded: try \(reader).readVarint())"
        case .uint64: return "try \(reader).readVarint()"
        case .int32, .sint32: return "try \(reader).readSint32()"
        case .enum:
            let enumType = swiftEnumName(f.enumType!)
            return "\(enumType)(rawValue: try \(reader).readSint32()) ?? \(enumType)()"
        case .int64, .sint64: return "try \(reader).readSint64()"
        case .bool: return "try \(reader).readBoolByte()"
        case .fixed32: return "try \(reader).readFixed32()"
        case .fixed64: return "try \(reader).readFixed64()"
        case .sfixed32: return "try \(reader).readSfixed32()"
        case .sfixed64: return "try \(reader).readSfixed64()"
        case .float: return "try \(reader).readFloat32()"
        case .double: return "try \(reader).readFloat64()"
        case .string: return "try \(reader).readString(budget: &budget)"
        case .bytes: return "try \(reader).readBytes(budget: &budget)"
        default: return "try \(reader).readSint32()"
        }
    }
}
