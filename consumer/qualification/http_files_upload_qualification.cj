package oros_linux

foreign {
    func ol_http_upload_mark(event: Int32): Unit
}

const ObserveUploadWait: Bool = true
func observeUploadSealWait(): Unit { unsafe { ol_http_upload_mark(5) } }
func observeUploadFollowerWait(): Unit { unsafe { ol_http_upload_mark(6) } }
