import AdaEngine
import Foundation
import MCP
import Testing

@testable import AdaMCPCore

@MainActor
struct ComponentInspectionTests {
    private struct Unregistered: Component {
        let privateCounter = 42
    }

    @Test
    func runtimeComponentsUseTheirWorldSchemaAccessor() async throws {
        let field = ReflectedComponentField(
            key: "points", label: "Points", kind: .int, isWritable: false,
            read: { _ in .int(42) },
            write: { _, _ in nil }
        )
        let descriptor = RuntimeComponentDescriptor(
            stableID: "game.Score", name: "Score", aliases: ["OldScore"],
            fields: [field], defaultValues: [.int(3)]
        )
        let world = World()
        world.registerRuntimeComponent(descriptor)
        let entity = world.spawn("Player") { descriptor.makeDefault() }
        let result = await runtime(world).callTool(name: "component.get", arguments: [
            "entityId": .int(entity.id), "componentType": "OldScore"
        ])
        let payload = try decode(result)
        #expect(payload["type"]?.stringValue == "game.Score")
        #expect(payload["inspectionSource"]?.stringValue == "runtime_schema")
        #expect(payload["aliases"]?.arrayValue == [.string("OldScore")])
        #expect(payload["fields"]?.objectValue?["points"]?.intValue == 42)
    }

    @Test
    func nativeStoredFieldsRequireAnExplicitOptIn() async throws {
        let world = World()
        let entity = world.spawn("Player") { Unregistered() }
        let arguments: [String: Value] = [
            "entityId": .int(entity.id), "componentType": .string(String(reflecting: Unregistered.self))
        ]
        let hidden = await runtime(world).callTool(name: "component.get", arguments: arguments)
        #expect(hidden.isError == true)
        let visible = await runtime(world, reflectNative: true).callTool(name: "component.get", arguments: arguments)
        let payload = try decode(visible)
        #expect(payload["fields"]?.objectValue?["privateCounter"]?.intValue == 42)
    }

    private func runtime(_ world: World, reflectNative: Bool = false) -> AdaMCPRuntime {
        let app = AppWorlds(main: world)
        return AdaMCPRuntime(
            appWorlds: app,
            registry: .init(),
            renderCaptureService: RenderCaptureService(appWorlds: app),
            reflectNativeComponents: reflectNative
        )
    }

    private func decode(_ result: CallTool.Result) throws -> [String: Value] {
        #expect(result.isError != true)
        let content = try #require(result.content.first)
        guard case let .text(text, _, _) = content else {
            throw AdaMCPError.invalidArguments("Expected JSON text")
        }
        let value = try JSONDecoder().decode(Value.self, from: Data(text.utf8))
        return try #require(value.objectValue)
    }
}
