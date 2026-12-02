# Third-party notices

Oros DNS wire parsing and HTTP/1.1 framing include source and tests adapted
from [Wirestack](https://github.com/lIlIIlIll/Wirestack/tree/d496a242fec98cc3271f8f71b5a79a3aba60feea),
commit `d496a242fec98cc3271f8f71b5a79a3aba60feea`, licensed under the Apache
License, Version 2.0. The full license is in [LICENSE](LICENSE). Modified files
identify their original path; see the [source inventory](docs/oros/wirestack-intake.md)
for exact source, test, and destination paths.

This subset does not contain Wirestack's AWS-LC provider, Public Suffix List,
or HTTP/2/HPACK tables. Their notices apply if those components are taken into
additional deliveries.

## RFC 3986

`oros.url` is Oros-authored code, not a Wirestack import: it appears nowhere in
the Wirestack source inventory and carries no upstream Apache-2.0 lineage.

It implements [RFC 3986](https://www.rfc-editor.org/rfc/rfc3986.txt) (STD 66,
January 2005), which the example consumer also quotes. The material reproduced
verbatim is the reference-resolution example table of §5.4.1 (23 rows) and
§5.4.2 (19 rows), used as test expectations in `examples/url/src/main.cj`. The
implementation is independently written; it quotes a few short grammar
productions in comments as section references (§2.3 unreserved set, the scheme
production in §3.1) and copies no RFC prose block, Appendix A collected ABNF,
or Appendix B regular expression.

RFC 3986 is an IETF document published before the current
[IETF Trust Legal Provisions](https://trustee.ietf.org/documents/trust-legal-provisions/tlp-5/),
so per those provisions §2.c it remains subject to the BCP 78 revision in
effect at publication
([RFC 3667](https://www.rfc-editor.org/rfc/rfc3667.txt), February 2004;
obsoleted by RFC 3978, March 2005). Its copyright notice reads
"Copyright (C) The Internet Society (2005). This document is subject to the
rights, licenses and restrictions contained in BCP 78, and except as set forth
therein, the authors retain all their rights."

Two clauses bear on this reproduction: RFC 3667 §3.3(E) grants the right to
extract, copy, distribute, modify and incorporate code and code fragments from
IETF documents for any purpose, not limited to the standards process; and
§5.4/§5.5 require the copyright notice and disclaimer on reproductions of IETF
documents. Those texts, as they appear in RFC 3986:

    Copyright (C) The Internet Society (2005).

    This document is subject to the rights, licenses and restrictions
    contained in BCP 78, and except as set forth therein, the authors
    retain all their rights.

    This document and the information contained herein are provided on an
    "AS IS" basis and THE CONTRIBUTOR, THE ORGANIZATION HE/SHE REPRESENTS
    OR IS SPONSORED BY (IF ANY), THE INTERNET SOCIETY AND THE INTERNET
    ENGINEERING TASK FORCE DISCLAIM ALL WARRANTIES, EXPRESS OR IMPLIED,
    INCLUDING BUT NOT LIMITED TO ANY WARRANTY THAT THE USE OF THE
    INFORMATION HEREIN WILL NOT INFRINGE ANY RIGHTS OR ANY IMPLIED
    WARRANTIES OF MERCHANTABILITY OR FITNESS FOR A PARTICULAR PURPOSE.

Attribution to IETF with the RFC number is requested by the current Legal
Provisions §4.d, and is given above. The full document is available from the
RFC Editor at the URL above.

The Apache-2.0 grant in [LICENSE](LICENSE) covers the Oros source that
implements this specification. It is not offered as a substitute for the terms
above, and no license is asserted here beyond what those terms grant.
