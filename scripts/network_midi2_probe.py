# Copyright (c) 2026 Peters Digital
# SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

"""Capture one M2-124-UM UDP session against a Windows MIDI Services peer."""

import argparse
import json
import math
import socket
import struct
import sys
import time


MAGIC = b"MIDI"
ENDPOINT_NAME = b"OMC Gate 0 Probe"
MAX_DATAGRAM = 1400
INVITE, ACCEPTED, PENDING = 0x01, 0x10, 0x11
PING, PONG = 0x20, 0x21
RETRANSMIT, RETRANSMIT_ERROR = 0x80, 0x81
BYE, BYE_REPLY, UMP = 0xF0, 0xF1, 0xFF
NAMES = {
    INVITE: "invitation", ACCEPTED: "accepted", PENDING: "pending",
    0x12: "authentication-required", 0x13: "user-authentication-required",
    PING: "ping", PONG: "ping-reply",
    RETRANSMIT: "retransmit-request", RETRANSMIT_ERROR: "retransmit-error",
    0x82: "session-reset", 0x83: "session-reset-reply", 0x8F: "nak",
    BYE: "bye", BYE_REPLY: "bye-reply", UMP: "ump-data",
}
UMP_WORD_COUNTS = (1, 1, 1, 2, 2, 4, 1, 1, 2, 2, 2, 3, 3, 4, 4, 4)


def command(code, specific=0, payload=b""):
    if len(payload) % 4 or len(payload) > 255 * 4:
        raise ValueError("Command payload must be aligned and at most 255 words")
    return struct.pack("!BBH", code, len(payload) // 4, specific) + payload


def decode(packet):
    if packet[:4] != MAGIC or len(packet) < 8 or len(packet) % 4:
        raise ValueError("Invalid MIDI datagram header or alignment")
    offset = len(MAGIC)
    while offset < len(packet):
        code, words, specific = struct.unpack_from("!BBH", packet, offset)
        offset += 4
        end = offset + words * 4
        if end > len(packet):
            raise ValueError("Truncated command payload")
        yield code, specific, packet[offset:end]
        offset = end


def identity(code, instance):
    product = instance.encode("ascii")
    padded_product = product + b"\0" * (-len(product) % 4)
    return command(code, (len(ENDPOINT_NAME) // 4) << 8, ENDPOINT_NAME + padded_product)


def ump_messages(payload):
    messages = []
    offset = 0
    while offset < len(payload):
        message_type = payload[offset] >> 4
        end = offset + UMP_WORD_COUNTS[message_type] * 4
        if end > len(payload):
            return []
        messages.append(payload[offset:end])
        offset = end
    return messages


def stream_text(status, value, prefix=b""):
    capacity = 14 - len(prefix)
    result = bytearray()
    for offset in range(0, len(value), capacity):
        end = offset + capacity
        if offset == 0:
            form = 0 if end >= len(value) else 1
        else:
            form = 3 if end >= len(value) else 2
        result.extend(struct.pack("!H", 0xF000 | (form << 10) | status))
        result.extend((prefix + value[offset:end]).ljust(14, b"\0"))
    return bytes(result)


def discovery_replies(message, instance):
    if len(message) != 16 or message[0] != 0xF0:
        return b""
    status = message[1]
    if status == 0x00:
        # One static bidirectional block on group 0. MIDI 2.0, with JR off.
        replies = (
            struct.pack("!4I", 0xF0010101, 0x81000200, 0, 0),
            # Development identity used only by this non-commercial bench probe.
            struct.pack("!4I", 0xF0020000, 0x007C0000, 0x01000100, 0),
            stream_text(0x03, ENDPOINT_NAME),
            stream_text(0x04, instance.encode("ascii")),
            struct.pack("!4I", 0xF0060200, 0, 0, 0),
        )
        return b"".join(reply for bit, reply in enumerate(replies) if message[7] & (1 << bit))
    if status == 0x05:
        return struct.pack("!4I", 0xF0060200, 0, 0, 0)
    if status == 0x10 and message[2] in (0, 0xFF):
        info = struct.pack("!4I", 0xF0118003, 0x00010000, 0, 0) if message[3] & 1 else b""
        name = stream_text(0x12, b"Probe Group", b"\0") if message[3] & 2 else b""
        return info + name
    return b""


def capture(started, direction, packet):
    row = {
        "elapsed_ms": round((time.monotonic() - started) * 1000, 3),
        "direction": direction,
        "hex": packet.hex(" "),
    }
    try:
        commands = list(decode(packet))
        row["commands"] = [
            {
                "type": NAMES.get(code, f"0x{code:02x}"),
                "specific": f"{specific:04x}",
                "words": [f"{word:08x}" for (word,) in struct.iter_unpack("!I", payload)],
            }
            for code, specific, payload in commands
        ]
    except ValueError as error:
        row["error"] = str(error)
        commands = []
    print(json.dumps(row), flush=True)
    return commands


def probe(sock, args):
    started = time.monotonic()
    deadline = started + args.seconds
    client = args.role == "client"
    peer = (socket.gethostbyname(args.peer), args.port) if client else None
    intro = identity(INVITE if client else ACCEPTED, args.instance)
    established = False
    next_invite = started
    next_ping = float("inf")
    next_ump = float("inf")
    next_idle = float("inf")
    ping_id = 0
    history = {}
    sequence = 0
    received_sequence = None
    received_ump = False
    requested = False
    sent_ump = False
    bye_sent = False
    rejected = False

    def send(body, target=None):
        packet = MAGIC + body
        if len(packet) > MAX_DATAGRAM:
            raise ValueError("Probe send exceeds the Windows UDP payload limit")
        sock.sendto(packet, target or peer)
        capture(started, "tx", packet)

    def send_ump(payload):
        nonlocal sequence
        body = command(UMP, sequence, payload)
        history[sequence] = body
        if len(history) > 64:
            history.pop(next(iter(history)))
        send(body)
        sequence = (sequence + 1) & 0xFFFF

    while (now := time.monotonic()) < deadline:
        if client and not established and now >= next_invite:
            send(intro)
            next_invite = now + 1
        if established and not bye_sent:
            if now >= next_ping:
                ping_id = (ping_id + 1) & 0xFFFFFFFF
                send(command(PING, payload=struct.pack("!I", ping_id)))
                next_ping = now + 2
            if now >= next_ump:
                send_ump(struct.pack("!II", 0x40E00000, 0x80000001))
                sent_ump = True
                next_ump = float("inf")
                next_idle = now + 0.2
            if now >= next_idle:
                send_ump(b"")
                next_idle = float("inf")
            if not args.drop and now >= deadline - args.observe_bye - 1:
                send(command(BYE, 0x0100))
                bye_sent = True

        try:
            packet, sender = sock.recvfrom(65535)
        except socket.timeout:
            continue
        if peer is not None and sender != peer:
            if not client and bye_sent and packet.startswith(MAGIC + bytes([INVITE])):
                capture(started, "rx", packet)
            continue
        for code, specific, payload in capture(started, "rx", packet):
            if code == PING and len(payload) == 4:
                send(command(PONG, payload=payload), sender)
            elif code == BYE:
                send(command(BYE_REPLY), sender)
                if args.refuse or bye_sent:
                    continue
                return 0 if received_ump and sent_ump else 1
            elif code == INVITE and not client:
                if args.refuse:
                    send(command(BYE, 0x4200), sender)
                    rejected = True
                    continue
                if not bye_sent:
                    peer = sender
                    send(intro)
            elif code in (PENDING, 0x12, 0x13) and client:
                if code != PENDING:
                    return 1
            elif established and code == UMP:
                if args.request_retransmit and payload and not requested:
                    send(command(RETRANSMIT, specific, struct.pack("!HH", 1, 0)))
                    requested = True
                # Windows repeats earlier commands for FEC and retransmit.
                if received_sequence is not None:
                    advance = (specific - received_sequence) & 0xFFFF
                    if not 0 < advance < 0x8000:
                        continue
                received_sequence = specific
                replies = bytearray()
                for message in ump_messages(payload):
                    received_ump |= message[0] >> 4 in (2, 4)
                    replies.extend(discovery_replies(message, args.instance))
                while replies:
                    # Each Stream reply is 16 bytes. Respect the command word limit.
                    send_ump(replies[:1008])
                    del replies[:1008]
                    next_idle = time.monotonic() + 0.2
            elif established and code == RETRANSMIT and len(payload) == 4:
                count, _ = struct.unpack("!HH", payload)
                pending = [
                    (specific + index) & 0xFFFF
                    for index in range(min(count or len(history), len(history)))
                ]
                if specific not in history:
                    first = next(iter(history), sequence)
                    send(command(RETRANSMIT_ERROR, 0x0100, struct.pack("!HH", first, 0)))
                else:
                    for entry in pending:
                        if entry not in history:
                            break
                        send(history[entry])

            accepted = code == ACCEPTED if client else code == INVITE
            if accepted and not established and not args.refuse:
                established = True
                next_ump = time.monotonic() + args.send_after
                next_ping = time.monotonic()
            if code == BYE_REPLY and rejected:
                return 0

    if received_ump and sent_ump:
        return 0
    print("Probe ended before bidirectional channel voice exchange", file=sys.stderr)
    return 1


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("role", choices=("host", "client"))
    parser.add_argument("--peer", help="Windows host IPv4 address or hostname in client mode")
    parser.add_argument("--bind", default="127.0.0.1", help="Local IPv4 interface")
    parser.add_argument("--port", type=int, default=55040)
    parser.add_argument("--instance", default="OMC-GATE-0")
    parser.add_argument("--seconds", type=float, default=40)
    parser.add_argument("--send-after", type=float, default=10)
    parser.add_argument("--observe-bye", type=float, default=5)
    parser.add_argument("--refuse", action="store_true", help="Refuse invitations as host")
    parser.add_argument("--drop", action="store_true", help="Close without sending BYE")
    parser.add_argument("--request-retransmit", action="store_true")
    args = parser.parse_args()
    if (args.role == "client") != bool(args.peer):
        parser.error("--peer is required for client and unavailable for host")
    if not all(math.isfinite(value) for value in (args.seconds, args.send_after, args.observe_bye)):
        parser.error("Timing arguments must be finite")
    if not 1 <= args.port <= 65535 or not 0 <= args.send_after < args.seconds:
        parser.error("Specify a valid port and a send delay shorter than the run")
    if not 0 <= args.observe_bye < args.seconds - 1:
        parser.error("BYE observation must leave time to establish a session")
    if args.refuse and args.role != "host":
        parser.error("--refuse is only available in host mode")
    if not 1 <= len(args.instance) <= 42 or not args.instance.isascii() or not args.instance.isprintable():
        parser.error("--instance must contain 1–42 printable ASCII characters")

    with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as sock:
        sock.bind((args.bind, args.port if args.role == "host" else 0))
        sock.settimeout(0.05)
        return probe(sock, args)


if __name__ == "__main__":
    sys.exit(main())
