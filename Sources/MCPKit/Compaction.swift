import Foundation

/// Byte-budget configuration for clamping MCP tool responses.
public struct CompactionBudget: Sendable, Equatable {
    public static let defaultMaxBytes = 32_768
    public static let minimumMaxBytes = 256

    public let maxBytes: Int

    public init(maxBytes: Int = CompactionBudget.defaultMaxBytes) {
        self.maxBytes = max(maxBytes, CompactionBudget.minimumMaxBytes)
    }
}

/// Compacted text payload with truncation metadata.
public struct CompactedText: Sendable, Codable, Equatable {
    public let text: String
    public let truncated: Bool
    public let originalBytes: Int

    public init(text: String, truncated: Bool, originalBytes: Int) {
        self.text = text
        self.truncated = truncated
        self.originalBytes = originalBytes
    }
}

/// Compacted list payload with truncation metadata.
public struct CompactedList<Item: Encodable & Sendable>: Encodable, Sendable {
    public let items: [Item]
    public let total: Int
    public let truncated: Bool
    public let omitted: Int

    public init(items: [Item], total: Int, truncated: Bool, omitted: Int) {
        self.items = items
        self.total = total
        self.truncated = truncated
        self.omitted = omitted
    }
}

/// Measure UTF-8 JSON byte length of any `Encodable` value.
public func jsonByteCount<T: Encodable>(_ value: T) throws -> Int {
    let encoder = JSONEncoder()
    encoder.outputFormatting = [.sortedKeys, .withoutEscapingSlashes]
    return try encoder.encode(value).count
}

/// Clamp a string to fit within the given UTF-8 byte budget without splitting multi-byte scalars.
public func compactText(_ text: String, budget: CompactionBudget = CompactionBudget()) -> CompactedText {
    let originalBytes = text.utf8.count
    if originalBytes <= budget.maxBytes {
        return CompactedText(text: text, truncated: false, originalBytes: originalBytes)
    }

    let suffix = "...[truncated]"
    let suffixBytes = suffix.utf8.count
    let allowedBytes = max(0, budget.maxBytes - suffixBytes)

    var collected = ""
    var used = 0
    for ch in text {
        let chBytes = String(ch).utf8.count
        if used + chBytes > allowedBytes {
            break
        }
        collected.append(ch)
        used += chBytes
    }
    return CompactedText(
        text: collected + suffix,
        truncated: true,
        originalBytes: originalBytes
    )
}

/// Fit as many leading items as possible within the byte budget.
public func compactList<Item: Encodable & Sendable>(
    _ items: [Item],
    budget: CompactionBudget = CompactionBudget()
) throws -> CompactedList<Item> {
    var kept: [Item] = []
    var usedBytes = 2 // "[]"

    for item in items {
        let itemBytes = try jsonByteCount(item)
        let separatorBytes = kept.isEmpty ? 0 : 1
        if usedBytes + separatorBytes + itemBytes > budget.maxBytes {
            break
        }
        kept.append(item)
        usedBytes += separatorBytes + itemBytes
    }

    let omitted = items.count - kept.count
    return CompactedList(
        items: kept,
        total: items.count,
        truncated: omitted > 0,
        omitted: omitted
    )
}
