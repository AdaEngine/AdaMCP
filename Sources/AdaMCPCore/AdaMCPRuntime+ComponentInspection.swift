import AdaEngine
import MCP

extension AdaMCPRuntime {
    func inspectComponent(_ component: any Component, in world: World) throws -> Value {
        var inspection = ComponentInspection()
        if let payload = component as? RuntimeComponentPayload {
            guard let descriptor = world.runtimeComponentDescriptor(id: payload.componentID) else {
                throw AdaMCPError.notInspectable(payload.stableID)
            }
            let fields = inspection.schemaFields(descriptor.fields, component: payload)
            return inspection.payload(
                type: descriptor.stableID,
                fields: fields,
                source: "runtime_schema",
                metadata: ["displayName": .string(descriptor.name), "aliases": .array(descriptor.aliases.prefix(128).map(Value.string))]
            )
        }

        if registry.descriptor(for: component) != nil {
            return try inspectValue(component)
        }

        let name = String(reflecting: type(of: component))
        if let descriptor = ComponentReflectionRegistry.descriptor(named: name)
            ?? (type(of: component) as? any ReflectableComponent.Type)?.componentDescriptor {
            let fields = inspection.schemaFields(descriptor.fields, component: component)
            return inspection.payload(type: name, fields: fields, source: "component_schema")
        }
        guard reflectNativeComponents, let fields = inspection.nativeFields(component) else {
            throw AdaMCPError.notInspectable(name)
        }
        return inspection.payload(type: name, fields: fields, source: "reflection")
    }
}

private struct ComponentInspection {
    private static let collectionLimit = 128
    private static let depthLimit = 6
    private static let stringLimit = 4096
    private var remainingValues = 512
    private var isPartial = false

    func payload(type: String, fields: [String: Value], source: String, metadata: [String: Value] = [:]) -> Value {
        var result: [String: Value] = [
            "type": .string(type),
            "kind": "component",
            "inspectionSource": .string(source),
            "readOnly": true,
            "summary": ["fieldCount": .int(fields.count)],
            "fields": .object(fields),
            "diagnostics": .array(isPartial ? [
                ["code": "partial_inspection", "message": "Some component fields could not be fully inspected."]
            ] : [])
        ]
        for (key, value) in metadata { result[key] = value }
        return .object(result)
    }

    mutating func schemaFields(_ schema: [ReflectedComponentField], component: any Component) -> [String: Value] {
        if let payload = component as? RuntimeComponentPayload, payload.values.count != schema.count {
            isPartial = true
            return [:]
        }
        var result: [String: Value] = [:]
        for (index, field) in schema.enumerated() {
            guard index < Self.collectionLimit, remainingValues > 0 else {
                isPartial = true
                break
            }
            if let value = field.read(component) {
                result[field.key] = runtimeValue(value, depth: 1)
            } else {
                result[field.key] = unavailable("field")
            }
        }
        return result
    }

    mutating func fields<Fields: Sequence, Field>(
        _ fields: Fields,
        read: (inout Self, Field) -> Value
    ) -> [String: Value] where Fields.Element == (String, Field) {
        var result: [String: Value] = [:]
        for (index, field) in fields.enumerated() {
            guard index < Self.collectionLimit, remainingValues > 0 else {
                isPartial = true
                break
            }
            result[field.0] = read(&self, field.1)
        }
        return result
    }

    mutating func runtimeValue(_ value: ReflectedFieldValue, depth: Int) -> Value {
        guard consume(depth: depth) else { return unavailable("limit") }
        switch value {
        case .null: return .null
        case let .bool(value): return .bool(value)
        case let .int(value): return .int(value)
        case let .double(value): return number(value)
        case let .string(value): return string(value)
        case let .array(values):
            return collection(values, count: values.count) { $0.runtimeValue($1, depth: depth + 1) }
        case let .object(values):
            return .object(fields(values.lazy.map { ($0.key, $0.value) }) { $0.runtimeValue($1, depth: depth + 1) })
        }
    }

    mutating func nativeFields(_ value: any Component) -> [String: Value]? {
        guard let mirror = safeMirror(value), mirror.displayStyle == .struct else { return nil }
        return storedFields(mirror, depth: 1)
    }

    private mutating func nativeValue(_ value: Any, depth: Int) -> Value {
        guard consume(depth: depth) else { return unavailable("limit") }
        if type(of: value) is AnyClass { return unavailable("reference") }
        // Unwrap optionals before scalar casts, which can implicitly peel away their wrappers.
        if let optional = value as? any InspectableOptional {
            guard let wrapped = optional.inspectionWrapped else { return .null }
            return nativeValue(wrapped, depth: depth + 1)
        }
        switch value {
        case let value as String: return string(value)
        case let value as Bool: return .bool(value)
        case let value as Int: return .int(value)
        case let value as Int8: return .int(Int(value))
        case let value as Int16: return .int(Int(value))
        case let value as Int32: return .int(Int(value))
        case let value as Int64: return Int(exactly: value).map(Value.int) ?? unavailable("integer_range")
        case let value as UInt: return Int(exactly: value).map(Value.int) ?? unavailable("integer_range")
        case let value as UInt8: return .int(Int(value))
        case let value as UInt16: return .int(Int(value))
        case let value as UInt32: return Int(exactly: value).map(Value.int) ?? unavailable("integer_range")
        case let value as UInt64: return Int(exactly: value).map(Value.int) ?? unavailable("integer_range")
        case let value as Double: return number(value)
        case let value as Float: return number(Double(value))
        case let value as any InspectableArray:
            let items = value.inspectionPrefix(Self.collectionLimit)
            return collection(items, count: value.inspectionCount) { $0.nativeValue($1, depth: depth + 1) }
        default:
            guard let mirror = safeMirror(value), mirror.displayStyle == .struct || mirror.displayStyle == .tuple else {
                return unavailable("unsupported")
            }
            return .object(storedFields(mirror, depth: depth + 1))
        }
    }

    private mutating func storedFields(_ mirror: Mirror, depth: Int) -> [String: Value] {
        fields(mirror.children.lazy.compactMap { child in child.label.map { ($0, child.value) } }) {
            $0.nativeValue($1, depth: depth)
        }
    }

    private func safeMirror(_ value: Any) -> Mirror? {
        // User-defined mirrors may execute arbitrary code or follow stored references.
        guard !(type(of: value) is AnyClass), !(value is any CustomReflectable) else { return nil }
        return Mirror(reflecting: value)
    }

    private mutating func collection<Element>(
        _ values: [Element],
        count: Int,
        read: (inout Self, Element) -> Value
    ) -> Value {
        var items: [Value] = []
        for value in values.prefix(Self.collectionLimit) {
            guard remainingValues > 0 else { break }
            items.append(read(&self, value))
        }
        guard items.count < count else { return .array(items) }
        isPartial = true
        return ["items": .array(items), "count": .int(count)]
    }

    private mutating func consume(depth: Int) -> Bool {
        guard depth <= Self.depthLimit, remainingValues > 0 else { return false }
        remainingValues -= 1
        return true
    }

    private mutating func unavailable(_ reason: String) -> Value {
        isPartial = true
        return ["$unavailable": .string(reason)]
    }

    private mutating func string(_ value: String) -> Value {
        let bytes = value.utf8.prefix(Self.stringLimit + 1)
        guard bytes.count > Self.stringLimit else { return .string(value) }
        isPartial = true
        return .string(String(decoding: bytes.prefix(Self.stringLimit), as: UTF8.self))
    }

    private mutating func number(_ number: Double) -> Value {
        number.isFinite ? .double(number) : unavailable("nonfinite")
    }
}

private protocol InspectableOptional {
    var inspectionWrapped: Any? { get }
}

extension Optional: InspectableOptional {
    fileprivate var inspectionWrapped: Any? { map { $0 as Any } }
}

private protocol InspectableArray {
    var inspectionCount: Int { get }
    func inspectionPrefix(_ limit: Int) -> [Any]
}

extension Array: InspectableArray {
    fileprivate var inspectionCount: Int { count }

    fileprivate func inspectionPrefix(_ limit: Int) -> [Any] {
        prefix(limit).map { $0 as Any }
    }
}
