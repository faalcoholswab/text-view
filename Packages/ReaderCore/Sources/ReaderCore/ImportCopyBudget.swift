public enum ImportCopyBudget {
    public static func requiredBytes(
        reportedSize: UInt64, written: UInt64, blockCount: UInt64, interval: UInt64
    ) -> UInt64 {
        let remainingExpected = reportedSize > written ? reportedSize - written : 0
        return min(interval, max(remainingExpected, blockCount))
    }
}
