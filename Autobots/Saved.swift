import Combine
import SwiftUI

/// A value that can be kept in the app's preferences.
protocol Savable {
    init?(saved: Any)
    var saved: Any? { get }
}

extension Savable {
    init?(saved: Any) { guard let value = saved as? Self else { return nil }; self = value }
    var saved: Any? { self }
}

extension Bool: Savable {}
extension Int: Savable {}
extension Double: Savable {}
extension String: Savable {}
extension CGFloat: Savable {
    init?(saved: Any) { guard let number = saved as? Double else { return nil }; self = number }
    var saved: Any? { Double(self) }
}

extension Savable where Self: RawRepresentable, RawValue == String {
    init?(saved: Any) { self.init(rawValue: saved as? String ?? "") }
    var saved: Any? { rawValue }
}

extension Savable where Self: Codable {
    init?(saved: Any) {
        guard let data = saved as? Data, let value = try? JSONDecoder().decode(Self.self, from: data) else { return nil }
        self = value
    }
    var saved: Any? { try? JSONEncoder().encode(self) }
}

/// A setting that keeps itself: it starts with what was saved last time, saves each change,
/// and tells the views and `$setting` subscribers. Self-tests change it without saving.
@propertyWrapper struct Saved<Value: Savable> {
    private let key: String
    private let subject: CurrentValueSubject<Value, Never>

    init(wrappedValue: Value, _ key: String) {
        self.key = key
        subject = CurrentValueSubject(UserDefaults.standard.object(forKey: key).flatMap(Value.init(saved:)) ?? wrappedValue)
    }

    @available(*, unavailable, message: "Only for properties of an ObservableObject")
    var wrappedValue: Value { get { fatalError() } set { fatalError() } }

    var projectedValue: AnyPublisher<Value, Never> { subject.eraseToAnyPublisher() }

    /// Swift calls this instead of `wrappedValue` in a class, which gives access to the object to notify.
    static subscript<Owner: ObservableObject>(
        _enclosingInstance owner: Owner,
        wrapped _: ReferenceWritableKeyPath<Owner, Value>,
        storage storage: ReferenceWritableKeyPath<Owner, Self>
    ) -> Value where Owner.ObjectWillChangePublisher == ObservableObjectPublisher {
        get { owner[keyPath: storage].subject.value }
        set {
            let setting = owner[keyPath: storage]
            owner.objectWillChange.send()
            setting.subject.send(newValue)
            if !isSelfTest { UserDefaults.standard.set(newValue.saved, forKey: setting.key) }
        }
    }
}
