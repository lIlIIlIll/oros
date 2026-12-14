#!/usr/bin/env bash
# Run against a consumer binary built from the same source snapshot by validate.sh.
set -euo pipefail
if (($# != 1)); then
    printf 'usage: %s <daily-consumer-executable>\n' "$0" >&2
    exit 2
fi
binary=$(realpath -- "$1")
[[ -x $binary ]]
exec unshare --user --map-root-user --net bash -euo pipefail -s -- "$binary" <<'NAMESPACE'
ip link set lo up
ip link add fixture0 type veth peer name fixture1
ip link set fixture0 up
ip link set fixture1 up
ip addr add 192.0.2.1/24 dev fixture0
ip addr add 192.0.2.2/24 dev fixture1
ip -6 addr add 2001:db8:1::1/64 dev fixture0 nodad
ip -6 addr add 2001:db8:1::2/64 dev fixture1 nodad
ip -6 route add ff00::/8 dev fixture0
interface=$(python3 -c 'import socket; print(socket.if_nametoindex("fixture0"))')
# Independent readback of an actual packet proves the route, not just send status.
PYTHONDONTWRITEBYTECODE=1 python3 - "$interface" <<'PEER'
import socket
import struct
import sys

index = int(sys.argv[1])
for af, group in ((socket.AF_INET, '239.10.15.17'), (socket.AF_INET6, 'ff02::115')):
    with socket.socket(af, socket.SOCK_DGRAM) as reader, socket.socket(af, socket.SOCK_DGRAM) as sender:
        reader.settimeout(2)
        data = socket.inet_pton(af, group)
        reader.bind(('', 0))
        port = reader.getsockname()[1]
        if af == socket.AF_INET:
            reader.setsockopt(socket.IPPROTO_IP, socket.IP_ADD_MEMBERSHIP, data + struct.pack('=II', 0, index))
            sender.setsockopt(socket.IPPROTO_IP, socket.IP_MULTICAST_IF, struct.pack('=III', 0, 0, index))
            destination = (group, port)
        else:
            reader.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_JOIN_GROUP, data + struct.pack('=I', index))
            sender.setsockopt(socket.IPPROTO_IPV6, socket.IPV6_MULTICAST_IF, index)
            destination = (group, port, 0, index)
        sender.sendto(b'qualification', destination)
        if reader.recv(32) != b'qualification':
            raise SystemExit('wrong fixture datagram')
        print(f'PASS independent {socket.AddressFamily(af).name} multicast route')
PEER
timeout --kill-after=2s 25s "$1" net-udp-groups "$interface" unused
NAMESPACE
