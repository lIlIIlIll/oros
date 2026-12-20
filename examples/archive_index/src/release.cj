package oros_archive_index

// The CLI chooses the exit status from the primary failure. Retain cleanup
// details separately, without losing either exception's existing cause chain.
class ReleaseFailure <: Exception {
    let failure: Exception
    init(failure: Exception) {
        super("Index resource cleanup failed")
        this.failure = failure
    }
}

func withRelease<R>(release: () -> Unit, work: () -> R): R {
    var primary: ?Exception = None
    var success = false
    try {
        let result = work()
        success = true
        result
    } catch (failure: Exception) {
        primary = Some(failure)
        throw failure
    } finally {
        try { release() }
        catch (secondary: Exception) {
            if (success) { throw secondary }
            if (let Some(first) <- primary && !refEq(first, secondary)) {
                let detail = ReleaseFailure(secondary)
                detail.causedBy = first.causedBy
                first.causedBy = Some(detail)
            }
            // An Error already unwinding has priority over ordinary cleanup exceptions.
        }
    }
}
