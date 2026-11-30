import Combine
import Foundation
import SwiftUI

enum DefaultsChanges {
    /// Compare literal defaults keys. Account and provider keys contain dots, which KVO treats as paths.
    static func publisher(for keys: Set<String>, in defaults: UserDefaults = .standard) -> AnyPublisher<Void, Never> {
        let keys = Array(keys)
        func values() -> [NSObject?] { keys.map { defaults.object(forKey: $0) as? NSObject } }
        return Deferred {
            NotificationCenter.default.publisher(for: UserDefaults.didChangeNotification, object: defaults)
                // RunLoop, not the main queue: a nested run loop inside a main-queue block (the window contract) still delivers.
                .debounce(for: .zero, scheduler: RunLoop.main)
                .map { _ in values() }
                .prepend(values())
                .removeDuplicates()
                .dropFirst()
                .map { _ in () }
        }.eraseToAnyPublisher()
    }
}

extension View {
    func onDefaultsChange(for keys: Set<String>, perform: @escaping () -> Void) -> some View {
        modifier(DefaultsChangeAction(keys: keys, action: perform))
    }
}

private struct DefaultsChangeAction: ViewModifier {
    let keys: Set<String>
    let action: () -> Void
    @State private var revision = 0

    func body(content: Content) -> some View {
        content.task(id: keys) {
            for await _ in DefaultsChanges.publisher(for: keys).values { revision += 1 }
        }
        .onChange(of: revision) { action() }
    }
}
