set pagination off
set confirm off
set debuginfod enabled off
set print thread-events off
set disable-randomization off
# One bundle encode/decode operation per process. SysV x86_64 passes the result
# slot in rdi; the first word is the native handle, invalidated by ol_zlib_end.
break ol_zlib_begin
break ol_zlib_end
run
set $slot = (void **)$rdi
finish
if (int)$eax != 0 || *$slot == 0
    quit 1
end
set $session = *$slot
continue
if $pc != (void *)ol_zlib_end || (void **)$rdi != $slot || *$slot != $session
    quit 1
end
finish
if (int)$eax != 0 || *$slot != 0
    quit 1
end
continue
if $_isvoid($_exitcode) || $_exitcode != $expected
    quit 1
end
printf "PASS zlib begin=1 end=1 same-handle cleared exit=%d\n", $_exitcode
