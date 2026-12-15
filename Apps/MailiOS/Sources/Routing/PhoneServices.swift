import Foundation

/// Typed holder for feature models that are not part of `AppEnvironment`: calendar connections, cloud sync,
/// system adapters. A feature registers its model in its `mailReady` hook (see `PhoneFeatureHooks`) and its
/// screens read it with `phone.services.resolve(...)`, so a new feature does not add a property to `PhoneMail`.
@MainActor
final class PhoneServices {
    static let shared = PhoneServices()

    private var items: [ObjectIdentifier: Any] = [:]

    init() {}

    func register<T>(_ value: T, as type: T.Type = T.self) {
        items[ObjectIdentifier(type)] = value
    }

    func resolve<T>(_ type: T.Type = T.self) -> T? {
        items[ObjectIdentifier(type)] as? T
    }

    func remove<T>(_ type: T.Type) {
        items[ObjectIdentifier(type)] = nil
    }
}
