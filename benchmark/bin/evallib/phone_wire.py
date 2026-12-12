"""The Fermix phone's wire, the phone's half: what `drive: phone` speaks.

The contract is `apps/fermix_core/priv/mobile/PROTOCOL.md` (with
`protocol.schema.json`, the fixtures and `noise_vectors.json` beside it). A paired
phone opens a TLS connection to the daemon's phone listener, trusting its
certificate by fingerprint, upgrades it to a WebSocket at `/ws`, and runs Noise
`IK` (`Noise_IK_25519_ChaChaPoly_SHA256`) as the initiator: the clear prelude
`FXM1` + `0x01`, then the standard first message, the prologue being
`fermix-mobile-v1` + the prelude. Every later WebSocket message is one Noise
transport message holding one plaintext frame, `uint32be header length | JSON
header | raw bytes`. A server event over 4,096 header bytes arrives as a run of
`event_part` frames, joined here into the one event it carries.

The primitives are the `cryptography` package's (X25519, ChaCha20-Poly1305) and the
standard library's SHA-256 and HMAC, the engine's own choices
(`FermixChannels.Mobile.Noise`); `bin/test_phone_drive.py` holds them to the
engine's vectors byte for byte. The WebSocket is the `websockets` package's Sans-I/O
client protocol driven in the caller's thread (`_WebSocket`), imported where a
connection opens, so a loader that only validates a suite needs neither.
"""

from __future__ import annotations

import base64
import hashlib
import hmac
import json
import socket
import ssl
import struct
import time

from cryptography.exceptions import InvalidTag
from cryptography.hazmat.primitives.asymmetric.x25519 import X25519PrivateKey, X25519PublicKey
from cryptography.hazmat.primitives.ciphers.aead import ChaCha20Poly1305
from cryptography.hazmat.primitives.serialization import Encoding, PublicFormat

PRELUDE = b"FXM1\x01"
PROLOGUE = b"fermix-mobile-v1" + PRELUDE
PROTOCOL_NAME = b"Noise_IK_25519_ChaChaPoly_SHA256"
# The protocol a phone speaks (mobile 3: any number of block types on a row).
PROTOCOL_VERSION = 3
MAX_NOISE_MESSAGE = 65_535
TAG_BYTES = 16
MAX_PLAINTEXT = MAX_NOISE_MESSAGE - TAG_BYTES
MAX_HEADER = 4_096
MAX_NONCE = 2**64 - 1
# The daemon rekeys a direction once it has carried this many frames
# (`Mobile.Session` `@rekey_after_frames`); the phone mirrors it exactly.
REKEY_AFTER_FRAMES = 1_048_576
# One `event_part` run: 2 to 18 frames, the event at most 1 MiB.
MAX_PARTS = 18
# Socket reads one WebSocket message may take before it is whole: a 65,535-byte
# message is about five TLS records; past this the stream is not the listener's.
MAX_READS_PER_MESSAGE = 1_024
READ_BYTES = 65_536
CLOSE_WAIT_S = 2.0
MAX_EVENT_BYTES = 1_048_576


class WireError(Exception):
    """The listener, the handshake or a frame broke the contract, or the
    connection closed: what was received so far stands, nothing more comes."""


# --- Noise --------------------------------------------------------------------

def public_key(private: bytes) -> bytes:
    """The X25519 public key of a 32-byte private key."""
    key = X25519PrivateKey.from_private_bytes(private)
    return key.public_key().public_bytes(Encoding.Raw, PublicFormat.Raw)


def dh(private: bytes, public: bytes) -> bytes:
    """X25519, refusing the all-zero result as the engine does."""
    try:
        shared = X25519PrivateKey.from_private_bytes(private).exchange(
            X25519PublicKey.from_public_bytes(public))
    except ValueError as exc:
        raise WireError(f"invalid remote key: {exc}") from exc
    return shared


def _hmac(key: bytes, data: bytes) -> bytes:
    return hmac.new(key, data, hashlib.sha256).digest()


def _hkdf(chaining_key: bytes, material: bytes) -> tuple[bytes, bytes]:
    temp = _hmac(chaining_key, material)
    first = _hmac(temp, b"\x01")
    return first, _hmac(temp, first + b"\x02")


def _nonce(counter: int) -> bytes:
    return b"\x00" * 4 + counter.to_bytes(8, "little")


class CipherState:
    """One direction's key and nonce; no key passes plaintext through."""

    def __init__(self, key: bytes | None = None):
        if key is not None and len(key) != 32:
            raise ValueError("a cipher key is 32 bytes")
        self.key = key
        self.nonce = 0

    def encrypt(self, ad: bytes, plaintext: bytes) -> bytes:
        if self.key is None:
            return plaintext
        if self.nonce >= MAX_NONCE:
            raise WireError("nonce exhausted")
        sealed = ChaCha20Poly1305(self.key).encrypt(_nonce(self.nonce), plaintext, ad)
        self.nonce += 1
        return sealed

    def decrypt(self, ad: bytes, ciphertext: bytes) -> bytes:
        if self.key is None:
            return ciphertext
        if self.nonce >= MAX_NONCE:
            raise WireError("nonce exhausted")
        if len(ciphertext) < TAG_BYTES:
            raise WireError("ciphertext shorter than its tag")
        try:
            opened = ChaCha20Poly1305(self.key).decrypt(_nonce(self.nonce), ciphertext, ad)
        except InvalidTag as exc:
            raise WireError("a frame failed authentication") from exc
        self.nonce += 1
        return opened

    def rekey(self) -> None:
        """Noise REKEY: the first 32 bytes of 32 zero bytes sealed at the last
        nonce become the key; the nonce goes on."""
        if self.key is None:
            raise WireError("rekey of a cipher with no key")
        sealed = ChaCha20Poly1305(self.key).encrypt(_nonce(MAX_NONCE), b"\x00" * 32, b"")
        self.key = sealed[:32]


class SymmetricState:
    """The handshake's chaining key, hash and cipher (Noise rev 34, section 5.2)."""

    def __init__(self, protocol_name: bytes):
        padded = (protocol_name.ljust(32, b"\x00") if len(protocol_name) <= 32
                  else hashlib.sha256(protocol_name).digest())
        self.chaining_key = padded
        self.handshake_hash = padded
        self.cipher = CipherState()

    def mix_hash(self, data: bytes) -> None:
        self.handshake_hash = hashlib.sha256(self.handshake_hash + data).digest()

    def mix_key(self, material: bytes) -> None:
        self.chaining_key, key = _hkdf(self.chaining_key, material)
        self.cipher = CipherState(key)

    def encrypt_and_hash(self, plaintext: bytes) -> bytes:
        sealed = self.cipher.encrypt(self.handshake_hash, plaintext)
        self.mix_hash(sealed)
        return sealed

    def decrypt_and_hash(self, ciphertext: bytes) -> bytes:
        opened = self.cipher.decrypt(self.handshake_hash, ciphertext)
        self.mix_hash(ciphertext)
        return opened

    def split(self) -> tuple[CipherState, CipherState]:
        first, second = _hkdf(self.chaining_key, b"")
        return CipherState(first), CipherState(second)


def initial_state(responder_static: bytes) -> SymmetricState:
    """Both sides' state before the first message: the protocol name, the
    prologue, then the responder's static key (IK's pre-message)."""
    state = SymmetricState(PROTOCOL_NAME)
    state.mix_hash(PROLOGUE)
    state.mix_hash(responder_static)
    return state


class Transport:
    """A finished handshake's two directions, rekeyed where the daemon rekeys."""

    def __init__(self, send: CipherState, receive: CipherState, handshake_hash: bytes):
        self.send_cipher = send
        self.receive_cipher = receive
        self.handshake_hash = handshake_hash
        self.send_frames = 0
        self.receive_frames = 0

    def encrypt(self, plaintext: bytes) -> bytes:
        if len(plaintext) > MAX_PLAINTEXT:
            raise WireError(f"a plaintext of {len(plaintext)} bytes is over {MAX_PLAINTEXT}")
        if self.send_frames >= REKEY_AFTER_FRAMES:
            self.send_cipher.rekey()
            self.send_frames = 0
        sealed = self.send_cipher.encrypt(b"", plaintext)
        self.send_frames += 1
        return sealed

    def decrypt(self, ciphertext: bytes) -> bytes:
        if len(ciphertext) > MAX_NOISE_MESSAGE:
            raise WireError(f"a message of {len(ciphertext)} bytes is over {MAX_NOISE_MESSAGE}")
        if self.receive_frames >= REKEY_AFTER_FRAMES:
            self.receive_cipher.rekey()
            self.receive_frames = 0
        opened = self.receive_cipher.decrypt(b"", ciphertext)
        self.receive_frames += 1
        return opened


class Initiator:
    """Noise IK as a paired phone runs it: one message out, one back."""

    def __init__(self, static_private: bytes, remote_static: bytes,
                 ephemeral_private: bytes | None = None):
        if len(static_private) != 32 or len(remote_static) != 32:
            raise ValueError("IK needs a 32-byte static key and the responder's 32-byte key")
        self.static_private = static_private
        self.remote_static = remote_static
        self.ephemeral_private = ephemeral_private or X25519PrivateKey.generate().private_bytes_raw()
        self.state = initial_state(remote_static)

    def write_first(self, payload: bytes = b"") -> bytes:
        """`-> e, es, s, ss`, behind the clear prelude."""
        ephemeral = public_key(self.ephemeral_private)
        self.state.mix_hash(ephemeral)
        self.state.mix_key(dh(self.ephemeral_private, self.remote_static))
        sealed_static = self.state.encrypt_and_hash(public_key(self.static_private))
        self.state.mix_key(dh(self.static_private, self.remote_static))
        sealed_payload = self.state.encrypt_and_hash(payload)
        return PRELUDE + ephemeral + sealed_static + sealed_payload

    def read_second(self, message: bytes) -> tuple[bytes, Transport]:
        """`<- e, ee, se`: the responder's payload and the transport."""
        if len(message) < 32 + TAG_BYTES or len(message) > MAX_NOISE_MESSAGE:
            raise WireError(f"a second handshake message of {len(message)} bytes")
        remote_ephemeral, sealed = message[:32], message[32:]
        self.state.mix_hash(remote_ephemeral)
        self.state.mix_key(dh(self.ephemeral_private, remote_ephemeral))
        self.state.mix_key(dh(self.static_private, remote_ephemeral))
        payload = self.state.decrypt_and_hash(sealed)
        send, receive = self.state.split()
        return payload, Transport(send, receive, self.state.handshake_hash)


def sas(handshake_hash: bytes) -> str:
    """The six digits a pairing shows (`noise_vectors.json` `sas`); a paired
    session never shows them, the vectors prove the hash with them."""
    value = struct.unpack(">I", _hmac(handshake_hash, b"fermix-mobile-sas-v1")[:4])[0]
    return f"{value % 1_000_000:06d}"


# --- frames -------------------------------------------------------------------

def encode_frame(header: dict, raw: bytes = b"") -> bytes:
    """One plaintext frame: the header's length, the header, the raw tail."""
    for key in ("v", "t", "seq"):
        if key not in header:
            raise WireError(f"a frame header needs `{key}`: {header!r}")
    data = json.dumps(header, ensure_ascii=False, separators=(",", ":")).encode("utf-8")
    if len(data) > MAX_HEADER:
        raise WireError(f"a header of {len(data)} bytes is over {MAX_HEADER}")
    plaintext = struct.pack(">I", len(data)) + data + raw
    if len(plaintext) > MAX_PLAINTEXT:
        raise WireError(f"a frame of {len(plaintext)} bytes is over {MAX_PLAINTEXT}")
    return plaintext


def decode_frame(plaintext: bytes) -> tuple[dict, bytes]:
    """A plaintext frame's header and raw tail."""
    if len(plaintext) < 4:
        raise WireError("a frame shorter than its length prefix")
    size = struct.unpack(">I", plaintext[:4])[0]
    if size > MAX_HEADER or 4 + size > len(plaintext):
        raise WireError(f"a header length of {size} in a {len(plaintext)}-byte frame")
    try:
        header = json.loads(plaintext[4:4 + size].decode("utf-8"))
    except (UnicodeDecodeError, ValueError) as exc:
        raise WireError(f"a header that is not JSON: {exc}") from exc
    if not isinstance(header, dict) or not isinstance(header.get("t"), str) \
            or not isinstance(header.get("v"), int) or not isinstance(header.get("seq"), int):
        raise WireError(f"a header without `v`, `t` and `seq`: {header!r}")
    return header, plaintext[4 + size:]


class PartRun:
    """Joins `event_part` frames into the event they carry (PROTOCOL.md,
    *Continuation frames*): the run's `v`, its first frame's `seq`."""

    def __init__(self):
        self.parts: list[tuple[dict, bytes]] = []

    def open(self) -> bool:
        return bool(self.parts)

    def feed(self, header: dict, raw: bytes) -> dict | None:
        """The logical event once the run is whole; None while it is not."""
        if header["t"] != "event_part":
            if self.parts:
                raise WireError(f"`{header['t']}` inside an event_part run")
            return header
        count, index = header.get("count"), header.get("index")
        first = self.parts[0][0] if self.parts else header
        if not isinstance(count, int) or not 2 <= count <= MAX_PARTS or count != first["count"]:
            raise WireError(f"an event_part run with count {count!r}")
        if index != len(self.parts) or header["seq"] != first["seq"] + len(self.parts):
            raise WireError(f"event_part {index!r} (seq {header['seq']}) out of order")
        if not raw:
            raise WireError("an event_part with no tail")
        self.parts.append((header, raw))
        if len(self.parts) < count:
            return None
        return self._join(first)

    def _join(self, first: dict) -> dict:
        text = b"".join(raw for _header, raw in self.parts)
        self.parts = []
        if len(text) > MAX_EVENT_BYTES:
            raise WireError(f"an event of {len(text)} bytes is over {MAX_EVENT_BYTES}")
        try:
            event = json.loads(text.decode("utf-8"))
        except (UnicodeDecodeError, ValueError) as exc:
            raise WireError(f"an event_part run that is not JSON: {exc}") from exc
        if not isinstance(event, dict) or not isinstance(event.get("t"), str):
            raise WireError("an event_part run whose event names no `t`")
        return {**event, "v": first["v"], "seq": first["seq"]}


# --- the connection -----------------------------------------------------------

def tls_context() -> ssl.SSLContext:
    """No certificate authority: the listener's certificate is the daemon's own,
    trusted by its fingerprint once the TLS handshake is done (`_pinned_tls`)."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
    context.check_hostname = False
    context.verify_mode = ssl.CERT_NONE
    return context


class Connection:
    """One paired phone's session: pinned TLS, a WebSocket, Noise IK, frames in
    `seq` order both ways."""

    def __init__(self, ws, transport: Transport):
        self._ws = ws
        self._transport = transport
        self._send_seq = 0
        self._receive_seq = 0
        self._parts = PartRun()
        self.version = PROTOCOL_VERSION
        self.last_send = time.monotonic()

    @classmethod
    def open(cls, phone: dict, timeout_s: float) -> "Connection":
        """Connect to the listener `phone` names (the seed's manifest:
        `host`, `port`, `tls_fingerprint`, `gateway_public_key`,
        `phone_private_key`) and run the handshake. The certificate is checked
        against the fingerprint before the upgrade request is written, so
        nothing reaches a listener that is not the seeded one."""
        tls = _pinned_tls(phone, timeout_s)
        try:
            ws = _WebSocket.upgrade(tls, f"ws://{phone['host']}:{phone['port']}/ws", timeout_s)
        except WireError:
            tls.close()
            raise
        try:
            transport = _handshake(ws, phone, timeout_s)
        except WireError:
            ws.close()
            raise
        return cls(ws, transport)

    def send(self, t: str, payload: dict, raw: bytes = b"") -> None:
        self._send_seq += 1
        header = {**payload, "v": self.version, "t": t, "seq": self._send_seq}
        self._send_bytes(self._transport.encrypt(encode_frame(header, raw)))

    def recv(self, deadline: float) -> dict | None:
        """The next whole server event, or None once `deadline` (monotonic) passes
        between frames. A run of `event_part` frames is one event."""
        for _frame in range(MAX_PARTS + 1):
            message = self._next_message(deadline)
            if message is None:
                return None
            event = self._event(message)
            if event is not None:
                return event
        raise WireError("an event_part run longer than its bound")

    def _next_message(self, deadline: float) -> bytes | str | None:
        """The next WebSocket message, or None at the deadline between events; an
        `event_part` run cut off by it is a WireError."""
        remaining = deadline - time.monotonic()
        if remaining <= 0 and not self._parts.open():
            return None
        try:
            return self._ws.recv(max(remaining, 0.001))
        except TimeoutError:
            if self._parts.open():
                raise WireError("an event_part run stopped before its last frame") from None
            return None

    def close(self) -> str | None:
        """Close the connection; why the close was not clean, or None."""
        return self._ws.close()

    def _event(self, message) -> dict | None:
        if not isinstance(message, bytes):
            raise WireError("the daemon sent a text message")
        header, raw = decode_frame(self._transport.decrypt(message))
        if header["seq"] != self._receive_seq + 1:
            raise WireError(f"server seq {header['seq']} after {self._receive_seq}")
        self._receive_seq = header["seq"]
        return self._parts.feed(header, raw)

    def _send_bytes(self, data: bytes) -> None:
        self._ws.send(data)
        self.last_send = time.monotonic()


class _WebSocket:
    """The WebSocket on the pinned TLS socket: `websockets`' Sans-I/O client protocol,
    driven in the caller's thread alone. The package's threaded clients read the
    socket in a thread of their own while the caller writes, and one SSL object read
    and written at once stalled about one upgrade in nine under TLS 1.3 here.
    Binary messages only, at most `MAX_NOISE_MESSAGE` bytes; the protocol answers a
    ping and a close itself."""

    def __init__(self, tls: ssl.SSLSocket, protocol):
        self._tls = tls
        self._protocol = protocol
        self._messages: list[bytes | str] = []
        self._fragments: list[bytes] = []

    @classmethod
    def upgrade(cls, tls: ssl.SSLSocket, uri: str, timeout_s: float) -> "_WebSocket":
        from websockets.client import ClientProtocol
        from websockets.http11 import Response
        from websockets.uri import parse_uri

        protocol = ClientProtocol(parse_uri(uri), max_size=MAX_NOISE_MESSAGE)
        protocol.send_request(protocol.connect())
        ws = cls(tls, protocol)
        ws._flush()
        deadline = time.monotonic() + timeout_s
        for _read in range(MAX_READS_PER_MESSAGE):
            events = ws._read(deadline, f"the listener did not answer the upgrade to {uri}")
            if protocol.handshake_exc is not None:
                raise WireError(f"the listener refused the upgrade to {uri}: "
                                f"{protocol.handshake_exc}")
            if events and isinstance(events[0], Response):
                ws._take(events[1:])
                return ws
        raise WireError(f"the upgrade answer from {uri} never ended")

    def send(self, data: bytes) -> None:
        self._protocol.send_binary(data)
        self._flush()

    def recv(self, timeout_s: float) -> bytes | str:
        """The next whole message; TimeoutError when none is whole within `timeout_s`."""
        deadline = time.monotonic() + timeout_s
        for _read in range(MAX_READS_PER_MESSAGE):
            if self._messages:
                return self._messages.pop(0)
            self._take(self._read(deadline, None))
        if self._messages:
            return self._messages.pop(0)
        raise WireError(f"no whole WebSocket message in {MAX_READS_PER_MESSAGE} reads")

    def close(self) -> str | None:
        """Close with 1000 and wait up to `CLOSE_WAIT_S` for the daemon's close; the
        socket is closed on every path. Why the close was not clean, or None: a
        daemon that already closed, or that does not answer the close, is said so."""
        from websockets.protocol import State

        try:
            if self._protocol.state is State.OPEN:
                self._protocol.send_close(1000)
                self._flush()
            return self._await_close(time.monotonic() + CLOSE_WAIT_S)
        except WireError as exc:
            # The daemon's close frame ends `_read` too, and here it is the answer.
            return None if self._protocol.close_rcvd is not None else str(exc)
        finally:
            self._tls.close()

    def _await_close(self, deadline: float) -> str | None:
        for _read in range(MAX_READS_PER_MESSAGE):
            if self._protocol.close_rcvd is not None:
                return None
            self._read(deadline, f"no close answer within {CLOSE_WAIT_S}s")
        return f"no close answer in {MAX_READS_PER_MESSAGE} reads"

    def _read(self, deadline: float, timeout_words: str | None) -> list:
        """One socket read fed to the protocol, and the events it made. TimeoutError
        past `deadline` (WireError with `timeout_words`); WireError once the daemon
        closed the connection."""
        remaining = deadline - time.monotonic()
        try:
            if remaining <= 0:
                raise TimeoutError
            self._tls.settimeout(remaining)
            data = self._tls.recv(READ_BYTES)
        except TimeoutError:
            if timeout_words is None:
                raise
            raise WireError(timeout_words) from None
        except OSError as exc:
            raise WireError(f"the connection to the daemon failed: {exc}") from exc
        if data:
            self._protocol.receive_data(data)
        else:
            self._protocol.receive_eof()
        events = self._protocol.events_received()
        self._flush()
        self._raise_if_closed(events, eof=not data)
        return events

    def _take(self, frames: list) -> None:
        from websockets.frames import Opcode

        for frame in frames:
            if frame.opcode not in (Opcode.BINARY, Opcode.TEXT, Opcode.CONT):
                continue
            self._fragments.append(frame.data)
            if frame.fin:
                data = b"".join(self._fragments)
                self._fragments = []
                self._messages.append(data if frame.opcode is not Opcode.TEXT else data.decode())

    def _raise_if_closed(self, events: list, eof: bool) -> None:
        from websockets.frames import Opcode
        from websockets.protocol import State

        closing = any(getattr(e, "opcode", None) is Opcode.CLOSE for e in events)
        if not (closing or eof or self._protocol.state is State.CLOSED):
            return
        self._take(events)
        if self._messages:
            return  # what came before the close is still read first
        raise WireError(f"the daemon closed the connection: {_close_words(self._protocol)}")

    def _flush(self) -> None:
        data = b"".join(self._protocol.data_to_send())
        if not data:
            return
        try:
            self._tls.settimeout(CLOSE_WAIT_S * 5)
            self._tls.sendall(data)
        except OSError as exc:
            raise WireError(f"the connection to the daemon failed: {exc}") from exc


def _pinned_tls(phone: dict, timeout_s: float) -> ssl.SSLSocket:
    """A TLS connection to the listener whose certificate is the seeded one."""
    address = (phone["host"], phone["port"])
    try:
        plain = socket.create_connection(address, timeout=timeout_s)
    except OSError as exc:
        raise WireError(f"cannot connect to the phone listener {address}: {exc}") from exc
    try:
        tls = tls_context().wrap_socket(plain, server_hostname=phone["host"])
    except OSError as exc:
        plain.close()
        raise WireError(f"the TLS handshake with {address} failed: {exc}") from exc
    seen = hashlib.sha256(tls.getpeercert(binary_form=True) or b"").hexdigest()
    if not hmac.compare_digest(seen, str(phone["tls_fingerprint"]).lower()):
        tls.close()
        raise WireError(f"the listener's certificate is {seen}, not the seeded "
                        f"{phone['tls_fingerprint']}")
    # Blocking from here, as websockets leaves a socket it opens itself: its reader
    # thread reads while the caller writes, and a timeout would end the connection
    # at the first quiet stretch. Each wait has its own deadline (`recv`).
    tls.settimeout(None)
    return tls


def _handshake(ws: _WebSocket, phone: dict, timeout_s: float) -> Transport:
    initiator = Initiator(base64.b64decode(phone["phone_private_key"]),
                          base64.b64decode(phone["gateway_public_key"]))
    try:
        ws.send(initiator.write_first())
        reply = ws.recv(timeout_s)
    except TimeoutError as exc:
        raise WireError(f"no handshake answer within {timeout_s}s") from exc
    except WireError as exc:
        raise WireError(f"the daemon refused the handshake: {exc}") from exc
    if not isinstance(reply, bytes):
        raise WireError("the daemon answered the handshake with a text message")
    payload, transport = initiator.read_second(reply)
    if payload:
        raise WireError("the daemon's handshake answer carried a payload")
    return transport


def _close_words(protocol) -> str:
    """The close code and reason the daemon gave, as PROTOCOL.md *Close codes* names them."""
    received = protocol.close_rcvd
    if received is None:
        return "no close frame"
    return f"{received.code} {received.reason!r}"
