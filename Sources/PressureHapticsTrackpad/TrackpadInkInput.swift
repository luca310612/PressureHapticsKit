/// Converts a single contact to absolute ink coordinates measured from the
/// canvas's top-left corner. Position and pressure are in the 0–1 range.
package struct TrackpadInkInput: Sendable {
    package struct Point: Sendable, Equatable {
        package let position: SIMD2<Double>
        package let pressure: Double

        fileprivate init(_ contact: PressureContact) {
            let position = SIMD2<Double>(contact.sample.position)
            self.position = SIMD2(min(1, max(0, position.x)), 1 - min(1, max(0, position.y)))
            pressure = contact.normalizedPressure / 10
        }
    }

    package enum Event: Sendable, Equatable {
        case began(Point)
        case moved(Point)
    }

    private struct ContactID: Hashable, Sendable {
        let id: Int32
        let generation: UInt64?

        init(_ contact: PressureContact) {
            id = contact.sample.id
            generation = contact.generation
        }
    }

    private var pen: ContactID?
    private var previousContacts: Set<ContactID> = []

    package init() {}

    /// Ends the stroke and skips any contacts already resting on the pad.
    package mutating func reset(ignoring contacts: [PressureContact] = []) {
        pen = nil
        previousContacts = Set(contacts.filter(isInContact).map(ContactID.init))
    }

    package mutating func consume(_ frame: PressureAnalysis) -> Event? {
        let contacts = frame.contacts.filter(isInContact)
        let previous = previousContacts
        previousContacts = Set(contacts.map(ContactID.init))

        if let pen,
           !frame.ended.contains(where: { ContactID($0) == pen }),
           let contact = contacts.first(where: { ContactID($0) == pen }) {
            return .moved(Point(contact))
        }

        pen = nil
        guard let contact = contacts.first(where: {
            !previous.contains(ContactID($0)) || frame.began.contains($0.sample.id)
        }) else { return nil }
        pen = ContactID(contact)
        return .began(Point(contact))
    }

    private func isInContact(_ contact: PressureContact) -> Bool {
        switch contact.sample.phase {
        case .making, .touching: true
        default: false
        }
    }
}
