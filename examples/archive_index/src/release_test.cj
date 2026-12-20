package oros_archive_index

import oros.db.{DbException, DbFailure}
import oros.os.OsException
import std.unittest.*
import std.unittest.testmacro.*

@Test
func failedLockReleaseCannotChangeThePrimaryStatus(): Unit {
    let previous = IllegalStateException("previous")
    let primary = DbException(DbFailure.Constraint, nativeStatus: 19)
    primary.causedBy = Some(previous)
    let closing = OsException(5)
    let error = @AssertThrows[DbException](withRelease<Int64>({ => throw closing }, { => throw primary }))
    @Expect(refEq(error, primary))
    @Expect(error.nativeStatus, 19)
    let detail = error.causedBy ?? throw IllegalStateException("Lost cleanup")
    let secondary = (detail as ReleaseFailure) ?? throw IllegalStateException("Wrong cause")
    @Expect(refEq(secondary.failure, closing))
    @Expect(refEq(secondary.causedBy ?? throw IllegalStateException("Lost previous"), previous))
    @Expect(refEq(@AssertThrows[OsException](withRelease<Int64>({ => throw closing }, { => 1 })), closing))
}
