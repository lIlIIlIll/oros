package tls_external_callbacks

import oros.tls.{TlsExternalDecryptor, TlsExternalKey, TlsExternalSigner}

public func readSigner(key: TlsExternalKey): TlsExternalSigner { key.signer }
public func readDecryptor(key: TlsExternalKey): ?TlsExternalDecryptor { key.decryptor }
