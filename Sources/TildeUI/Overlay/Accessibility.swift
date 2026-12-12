import ApplicationServices

extension AXUIElement {
    /// The value of an attribute, or nil when the element has none of this type.
    func attribute<T>(_ name: String) -> T? {
        var value: CFTypeRef?
        guard AXUIElementCopyAttributeValue(self, name as CFString, &value) == .success, let value else {
            return nil
        }
        return Self.cast(value)
    }

    /// Reads several attributes in one IPC. Missing or errored entries are omitted.
    func attributes(_ names: [String]) -> [String: CFTypeRef] {
        var values: CFArray?
        let status = AXUIElementCopyMultipleAttributeValues(self, names as CFArray, [], &values)
        guard status == .success, let list = values as? [AnyObject], list.count == names.count else {
            return [:]
        }
        var result: [String: CFTypeRef] = [:]
        result.reserveCapacity(names.count)
        for (name, value) in zip(names, list) {
            // AXError values appear as AXValue with type .axError when an attribute is absent.
            if CFGetTypeID(value) == AXValueGetTypeID(), AXValueGetType(value as! AXValue) == .axError {
                continue
            }
            result[name] = value
        }
        return result
    }

    static func cast<T>(_ value: CFTypeRef) -> T? {
        // AXUIElement and AXValue are CF types, which `as?` does not check.
        if T.self == AXUIElement.self {
            return CFGetTypeID(value) == AXUIElementGetTypeID() ? (value as! T) : nil
        }
        if T.self == AXValue.self {
            return CFGetTypeID(value) == AXValueGetTypeID() ? (value as! T) : nil
        }
        if T.self == [AXUIElement].self {
            return (value as? [AXUIElement]) as? T
        }
        return value as? T
    }

    static func frame(from values: [String: CFTypeRef]) -> CGRect? {
        guard let rawPos = values[kAXPositionAttribute], let rawSize = values[kAXSizeAttribute],
              let position: AXValue = cast(rawPos), let size: AXValue = cast(rawSize)
        else {
            return nil
        }
        var origin = CGPoint.zero
        var extent = CGSize.zero
        guard AXValueGetValue(position, .cgPoint, &origin), AXValueGetValue(size, .cgSize, &extent) else {
            return nil
        }
        return CGRect(origin: origin, size: extent)
    }

    /// The element's frame in Quartz screen coordinates (one batched IPC).
    var frame: CGRect? {
        Self.frame(from: attributes([kAXPositionAttribute, kAXSizeAttribute]))
    }
}
