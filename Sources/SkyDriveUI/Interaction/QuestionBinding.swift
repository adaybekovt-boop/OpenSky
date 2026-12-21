/// Ties «да» to the question that is on screen: a press on a card whose question has since been answered,
/// timed out or replaced answers nothing.
public struct QuestionBinding<Request: Equatable & Sendable>: Sendable {
    private var next = 0
    public private(set) var id: Int?
    public private(set) var request: Request?

    public init() {}

    /// Shows `request`: a new id unless it is the very question already on screen.
    public mutating func present(_ request: Request) -> (id: Int, isNew: Bool) {
        if let id, self.request == request { return (id, false) }
        next += 1
        id = next
        self.request = request
        return (next, true)
    }

    public mutating func resolve() {
        id = nil
        request = nil
    }

    /// True only while question `id` is still the one `pending` is waiting on.
    public func mayAnswer(id: Int, pending: Request?) -> Bool {
        guard let pending, id == self.id else { return false }
        return pending == request
    }
}
