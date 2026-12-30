import Foundation

public enum LoadState<Value: Sendable>: Sendable {
    case idle
    case loading(previous: Value?)
    case loaded(Value)
    case failed(previous: Value?, failure: BrowserFailure)

    public var snapshot: Value? {
        switch self {
        case .idle: nil
        case .loading(let previous), .failed(let previous, _): previous
        case .loaded(let value): value
        }
    }

    public var isStale: Bool {
        if case .failed(previous: .some, failure: _) = self { return true }
        return false
    }

    public var isLoading: Bool {
        if case .loading = self { return true }
        return false
    }

    public var isLoaded: Bool {
        if case .loaded = self { return true }
        return false
    }

    public var hasSnapshot: Bool {
        snapshot != nil
    }

    public var failure: BrowserFailure? {
        if case .failed(_, let failure) = self { return failure }
        return nil
    }

    public func map<Transformed: Sendable>(_ transform: (Value) -> Transformed) -> LoadState<Transformed> {
        switch self {
        case .idle:
            return .idle
        case .loading(let previous):
            return .loading(previous: previous.map(transform))
        case .loaded(let value):
            return .loaded(transform(value))
        case .failed(let previous, let failure):
            return .failed(previous: previous.map(transform), failure: failure)
        }
    }
}

extension LoadState: Equatable where Value: Equatable {}
