package oros.env

import std.env.getHomeDirectory
import std.unittest.*
import std.unittest.testmacro.*

@Test
func expandsOnlyHomeFormsAndLeavesOtherInputUntouched(): Unit {
    let home = getHomeDirectory().toString()
    @Expect(expandUserHome("~"), home)
    @Expect(expandUserHome("~/a/../b"), home + "/a/../b")
    @Expect(expandUserHome("~user"), "~user")
    @Expect(expandUserHome("~\\a"), "~\\a")
    @Expect(expandUserHome(""), "")
    @Expect(expandUserHome("relative/a"), "relative/a")
    @Expect(expandUserHome("/absolute"), "/absolute")
}
