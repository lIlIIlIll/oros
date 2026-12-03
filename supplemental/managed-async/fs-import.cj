package fs_import_probe

import oros.fs.OpenMode

main(): Unit {
    let declared = match (OpenMode.ReadWrite) { case ReadWrite => true; case _ => false }
    if (!declared) { throw IllegalStateException("wrong mode") }
    println("pure program returned")
}
