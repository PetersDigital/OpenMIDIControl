// Copyright (c) 2026 Peters Digital
// SPDX-License-Identifier: GPL-3.0-or-later OR LicenseRef-Commercial

/* Strict ES5 OMC-HP v1.0 wire codec, CC framer, and session helper for Cubase MIDI Remote. */
(function (root) {
    var PROTOCOL_MAJOR = 1;
    var PROTOCOL_MINOR = 0;
    var MAX_ENVELOPE_BYTES = 4096;
    var HEADER_BYTES = 10;
    var CRC_BYTES = 2;
    var MAX_BODY_BYTES = MAX_ENVELOPE_BYTES - HEADER_BYTES - CRC_BYTES;

    var DATA_CC_MIN = 102;
    var DATA_CC_MAX = 113;
    var SYMBOL_COUNT = 12;
    var FRAME_DATA_BYTES = 7;
    var FRAME_WIRE_BYTES = 9;
    var BEGIN_CC = 114;
    var END_CC = 115;
    var FRAME_ACK_CC = 116;
    var FRAME_NACK_CC = 117;
    var CONTROL_CHANNEL = 14;
    var METADATA_CHANNEL = 15;

    var MSG = {
        HELLO: 0x01,
        WELCOME: 0x02,
        CAPABILITIES: 0x03,
        SNAPSHOT_REQUEST: 0x04,
        SNAPSHOT_BEGIN: 0x05,
        STRIP_STATE: 0x06,
        PARAMETER_STATE: 0x07,
        TRANSPORT_STATE: 0x08,
        BANK_STATE: 0x09,
        SNAPSHOT_END: 0x0A,
        DELTA: 0x0B,
        GESTURE_BEGIN: 0x0C,
        GESTURE_VALUE: 0x0D,
        GESTURE_END: 0x0E,
        ACTION: 0x0F,
        ACK: 0x10,
        NACK: 0x11,
        PING: 0x12,
        PONG: 0x13,
        GOODBYE: 0x14
    };

    var ERR = {
        UNSPECIFIED: 0,
        UNSUPPORTED_MAJOR: 1,
        INVALID_SESSION: 2,
        CRC_FAILED: 3,
        MALFORMED_FRAME: 4,
        PAYLOAD_TOO_LARGE: 5,
        REMAPPED_TARGET: 6,
        AUTOMATION_WRITE_PROTECTED: 7,
        BUSY: 8
    };

    var ACK_STATUS = {
        APPLIED: 0,
        DUPLICATE: 1,
        IGNORED: 2
    };

    function crc8Atm(marker, bytes, length) {
        var crc = marker & 0xFF;
        var i, bit;
        for (i = 0; i < length; i++) {
            crc ^= bytes[i] & 0xFF;
            for (bit = 0; bit < 8; bit++) {
                crc = ((crc << 1) ^ ((crc & 0x80) !== 0 ? 7 : 0)) & 0xFF;
            }
        }
        return crc;
    }

    function crc16CcittFalse(bytes, start, end) {
        var s = start || 0;
        var e = end === undefined ? bytes.length : end;
        var crc = 0xFFFF;
        var i, bit;
        for (i = s; i < e; i++) {
            crc ^= (bytes[i] & 0xFF) << 8;
            for (bit = 0; bit < 8; bit++) {
                crc = (crc & 0x8000) !== 0 ? ((crc << 1) ^ 0x1021) : (crc << 1);
                crc &= 0xFFFF;
            }
        }
        return crc;
    }

    function encodeUtf8(str) {
        var out = [];
        var i, code, low, cp;
        for (i = 0; i < str.length; i++) {
            code = str.charCodeAt(i);
            if (code < 0x80) {
                out.push(code);
            } else if (code < 0x800) {
                out.push(0xC0 | (code >> 6), 0x80 | (code & 0x3F));
            } else if (code >= 0xD800 && code <= 0xDBFF) {
                if (i + 1 >= str.length) return null;
                low = str.charCodeAt(++i);
                if (low < 0xDC00 || low > 0xDFFF) return null;
                cp = 0x10000 + (((code - 0xD800) << 10) | (low - 0xDC00));
                out.push(
                    0xF0 | (cp >> 18),
                    0x80 | ((cp >> 12) & 0x3F),
                    0x80 | ((cp >> 6) & 0x3F),
                    0x80 | (cp & 0x3F)
                );
            } else if (code >= 0xDC00 && code <= 0xDFFF) {
                return null;
            } else {
                out.push(
                    0xE0 | (code >> 12),
                    0x80 | ((code >> 6) & 0x3F),
                    0x80 | (code & 0x3F)
                );
            }
        }
        return out;
    }

    function decodeUtf8(bytes, offset, length) {
        var out = '';
        var end = offset + length;
        var i = offset;
        var b0, b1, b2, b3, cp;
        while (i < end) {
            b0 = bytes[i++] & 0xFF;
            if (b0 < 0x80) {
                out += String.fromCharCode(b0);
            } else if ((b0 & 0xE0) === 0xC0) {
                if (i >= end) return null;
                b1 = bytes[i++] & 0xFF;
                if ((b1 & 0xC0) !== 0x80) return null;
                cp = ((b0 & 0x1F) << 6) | (b1 & 0x3F);
                if (cp < 0x80) return null;
                out += String.fromCharCode(cp);
            } else if ((b0 & 0xF0) === 0xE0) {
                if (i + 1 >= end) return null;
                b1 = bytes[i++] & 0xFF;
                b2 = bytes[i++] & 0xFF;
                if ((b1 & 0xC0) !== 0x80 || (b2 & 0xC0) !== 0x80) return null;
                cp = ((b0 & 0x0F) << 12) | ((b1 & 0x3F) << 6) | (b2 & 0x3F);
                if (cp < 0x800 || (cp >= 0xD800 && cp <= 0xDFFF)) return null;
                out += String.fromCharCode(cp);
            } else if ((b0 & 0xF8) === 0xF0) {
                if (i + 2 >= end) return null;
                b1 = bytes[i++] & 0xFF;
                b2 = bytes[i++] & 0xFF;
                b3 = bytes[i++] & 0xFF;
                if ((b1 & 0xC0) !== 0x80 || (b2 & 0xC0) !== 0x80 || (b3 & 0xC0) !== 0x80) return null;
                cp = ((b0 & 0x07) << 18) | ((b1 & 0x3F) << 12) | ((b2 & 0x3F) << 6) | (b3 & 0x3F);
                if (cp < 0x10000 || cp > 0x10FFFF) return null;
                cp -= 0x10000;
                out += String.fromCharCode(0xD800 + (cp >> 10), 0xDC00 + (cp & 0x3FF));
            } else {
                return null;
            }
        }
        return out;
    }

    function Writer() {
        this.bytes = [];
    }
    Writer.prototype.u8 = function (v) {
        this.bytes.push(v & 0xFF);
    };
    Writer.prototype.i8 = function (v) {
        this.bytes.push(v & 0xFF);
    };
    Writer.prototype.u16 = function (v) {
        this.bytes.push((v >>> 8) & 0xFF, v & 0xFF);
    };
    Writer.prototype.i16 = function (v) {
        this.u16(v & 0xFFFF);
    };
    Writer.prototype.u32 = function (v) {
        this.bytes.push(
            (v >>> 24) & 0xFF,
            (v >>> 16) & 0xFF,
            (v >>> 8) & 0xFF,
            v & 0xFF
        );
    };
    Writer.prototype.str8 = function (str) {
        var encoded = encodeUtf8(str || '');
        if (!encoded || encoded.length > 255) {
            throw new Error('Invalid or oversized str8');
        }
        this.u8(encoded.length);
        for (var i = 0; i < encoded.length; i++) {
            this.bytes.push(encoded[i]);
        }
    };

    function Reader(bytes, start, end) {
        this.bytes = bytes;
        this.offset = start;
        this.end = end;
        this.error = null;
    }
    Reader.prototype.require = function (count) {
        if (this.offset + count > this.end) {
            this.error = 'malformedBody';
            return false;
        }
        return true;
    };
    Reader.prototype.u8 = function () {
        if (!this.require(1)) return 0;
        return this.bytes[this.offset++] & 0xFF;
    };
    Reader.prototype.i8 = function () {
        var v = this.u8();
        return v >= 0x80 ? v - 0x100 : v;
    };
    Reader.prototype.u16 = function () {
        if (!this.require(2)) return 0;
        var v = ((this.bytes[this.offset] & 0xFF) << 8) | (this.bytes[this.offset + 1] & 0xFF);
        this.offset += 2;
        return v;
    };
    Reader.prototype.i16 = function () {
        var v = this.u16();
        return v >= 0x8000 ? v - 0x10000 : v;
    };
    Reader.prototype.u32 = function () {
        if (!this.require(4)) return 0;
        var v = (
            ((this.bytes[this.offset] & 0xFF) << 24) |
            ((this.bytes[this.offset + 1] & 0xFF) << 16) |
            ((this.bytes[this.offset + 2] & 0xFF) << 8) |
            (this.bytes[this.offset + 3] & 0xFF)
        ) >>> 0;
        this.offset += 4;
        return v;
    };
    Reader.prototype.str8 = function () {
        var len = this.u8();
        if (this.error || !this.require(len)) return '';
        var decoded = decodeUtf8(this.bytes, this.offset, len);
        this.offset += len;
        if (decoded === null) {
            this.error = 'invalidUtf8';
            return '';
        }
        return decoded;
    };

    function writeBody(w, type, payload) {
        if (type === MSG.HELLO) {
            w.u8(payload.clientMajor);
            w.u8(payload.clientMinor);
            w.u32(payload.requestedCapabilities);
            w.str8(payload.clientName);
        } else if (type === MSG.WELCOME) {
            w.u8(payload.hostMajor);
            w.u8(payload.hostMinor);
            w.u16(payload.assignedSessionId);
            w.u32(payload.capabilities);
            w.str8(payload.adapterName);
            w.str8(payload.hostVersion);
        } else if (type === MSG.CAPABILITIES) {
            w.u32(payload.mask);
            w.u8(payload.stripCount);
            w.u8(payload.quickControlCount);
            w.u8(payload.eqBandCount);
            w.u8(payload.sendCount);
        } else if (type === MSG.SNAPSHOT_REQUEST) {
            w.u8(payload.scopeFlags);
            w.u8(payload.reason);
        } else if (type === MSG.SNAPSHOT_BEGIN) {
            w.u32(payload.revision);
            w.u8(payload.stripCount);
            w.u8(payload.scopeFlags);
        } else if (type === MSG.STRIP_STATE) {
            w.u32(payload.revision);
            w.u8(payload.slot);
            w.u8(payload.present ? 1 : 0);
            if (payload.present) {
                w.u8(payload.channelType);
                w.i16(payload.mixerIndex);
                w.u16(payload.availabilityMask);
                w.u16(payload.flags);
                w.u32(payload.colorRgba);
                w.str8(payload.trackId);
                w.str8(payload.title);
                w.u16(payload.volume14);
                w.str8(payload.volumeDisplay);
                w.u16(payload.pan14);
                w.str8(payload.panDisplay);
            }
        } else if (type === MSG.PARAMETER_STATE) {
            w.u32(payload.revision);
            w.u8(payload.domain);
            w.u8(payload.slot);
            w.u8(payload.paramIndex);
            w.u8(payload.availability);
            w.u16(payload.value14);
            w.str8(payload.label);
            w.str8(payload.display);
            w.str8(payload.units);
        } else if (type === MSG.TRANSPORT_STATE) {
            w.u32(payload.revision);
            w.u8(payload.flags);
            w.u32(payload.bpmX100);
            w.str8(payload.timeString);
            w.str8(payload.timeFormat);
        } else if (type === MSG.BANK_STATE) {
            w.u32(payload.revision);
            w.u16(payload.bankOffset);
            w.u16(payload.totalVisibleTracks);
            w.u8(payload.followLocked ? 1 : 0);
            w.i8(payload.selectedSlot);
            w.str8(payload.selectedTrackId);
        } else if (type === MSG.SNAPSHOT_END) {
            w.u32(payload.revision);
            w.u16(payload.itemCount);
        } else if (type === MSG.DELTA) {
            w.u32(payload.revision);
            w.u8(payload.kind);
            w.u8(payload.slot);
            w.u8(payload.fieldOrParam);
            w.u8(payload.availability);
            w.u16(payload.value14);
            w.str8(payload.text);
            w.str8(payload.units);
        } else if (type === MSG.GESTURE_BEGIN) {
            w.u8(payload.domain);
            w.u8(payload.slot);
            w.u8(payload.paramIndex);
            w.str8(payload.targetId);
        } else if (type === MSG.GESTURE_VALUE) {
            w.u8(payload.domain);
            w.u8(payload.slot);
            w.u8(payload.paramIndex);
            w.u16(payload.value14);
            w.u16(payload.revision);
        } else if (type === MSG.GESTURE_END) {
            w.u8(payload.domain);
            w.u8(payload.slot);
            w.u8(payload.paramIndex);
            w.u16(payload.finalValue14);
            w.u8(payload.cancelled ? 1 : 0);
        } else if (type === MSG.ACTION) {
            w.u8(payload.actionCode);
            w.u8(payload.slot);
            w.u8(payload.paramIndex);
            w.i16(payload.arg);
            w.str8(payload.targetId);
        } else if (type === MSG.ACK) {
            w.u16(payload.ackedSequence);
            w.u8(payload.ackedType);
            w.u8(payload.status || 0);
        } else if (type === MSG.NACK) {
            w.u16(payload.nackedSequence);
            w.u8(payload.nackedTypeId);
            w.u8(payload.errorCode);
            w.str8(payload.detail);
        } else if (type === MSG.PING) {
            w.u32(payload.nonce);
        } else if (type === MSG.PONG) {
            w.u32(payload.nonce);
            w.u32(payload.uptimeMs);
        } else if (type === MSG.GOODBYE) {
            w.u8(payload.reason);
        } else {
            throw new Error('Unsupported messageType ' + type);
        }
    }

    function readBody(r, type) {
        var payload = {};
        var flag;
        if (type === MSG.HELLO) {
            payload.clientMajor = r.u8();
            payload.clientMinor = r.u8();
            payload.requestedCapabilities = r.u32();
            payload.clientName = r.str8();
        } else if (type === MSG.WELCOME) {
            payload.hostMajor = r.u8();
            payload.hostMinor = r.u8();
            payload.assignedSessionId = r.u16();
            payload.capabilities = r.u32();
            payload.adapterName = r.str8();
            payload.hostVersion = r.str8();
        } else if (type === MSG.CAPABILITIES) {
            payload.mask = r.u32();
            payload.stripCount = r.u8();
            payload.quickControlCount = r.u8();
            payload.eqBandCount = r.u8();
            payload.sendCount = r.u8();
        } else if (type === MSG.SNAPSHOT_REQUEST) {
            payload.scopeFlags = r.u8();
            payload.reason = r.u8();
        } else if (type === MSG.SNAPSHOT_BEGIN) {
            payload.revision = r.u32();
            payload.stripCount = r.u8();
            payload.scopeFlags = r.u8();
        } else if (type === MSG.STRIP_STATE) {
            payload.revision = r.u32();
            payload.slot = r.u8();
            flag = r.u8();
            if (flag !== 0 && flag !== 1) return null;
            payload.present = flag === 1;
            if (payload.present) {
                payload.channelType = r.u8();
                payload.mixerIndex = r.i16();
                payload.availabilityMask = r.u16();
                payload.flags = r.u16();
                payload.colorRgba = r.u32();
                payload.trackId = r.str8();
                payload.title = r.str8();
                payload.volume14 = r.u16();
                payload.volumeDisplay = r.str8();
                payload.pan14 = r.u16();
                payload.panDisplay = r.str8();
            }
        } else if (type === MSG.PARAMETER_STATE) {
            payload.revision = r.u32();
            payload.domain = r.u8();
            if (payload.domain > 3) return null;
            payload.slot = r.u8();
            payload.paramIndex = r.u8();
            payload.availability = r.u8();
            if (payload.availability > 3) return null;
            payload.value14 = r.u16();
            payload.label = r.str8();
            payload.display = r.str8();
            payload.units = r.str8();
        } else if (type === MSG.TRANSPORT_STATE) {
            payload.revision = r.u32();
            payload.flags = r.u8();
            payload.bpmX100 = r.u32();
            payload.timeString = r.str8();
            payload.timeFormat = r.str8();
        } else if (type === MSG.BANK_STATE) {
            payload.revision = r.u32();
            payload.bankOffset = r.u16();
            payload.totalVisibleTracks = r.u16();
            flag = r.u8();
            if (flag !== 0 && flag !== 1) return null;
            payload.followLocked = flag === 1;
            payload.selectedSlot = r.i8();
            payload.selectedTrackId = r.str8();
        } else if (type === MSG.SNAPSHOT_END) {
            payload.revision = r.u32();
            payload.itemCount = r.u16();
        } else if (type === MSG.DELTA) {
            payload.revision = r.u32();
            payload.kind = r.u8();
            if (payload.kind > 3) return null;
            payload.slot = r.u8();
            payload.fieldOrParam = r.u8();
            payload.availability = r.u8();
            if (payload.availability > 3) return null;
            payload.value14 = r.u16();
            payload.text = r.str8();
            payload.units = r.str8();
        } else if (type === MSG.GESTURE_BEGIN) {
            payload.domain = r.u8();
            if (payload.domain > 3) return null;
            payload.slot = r.u8();
            payload.paramIndex = r.u8();
            payload.targetId = r.str8();
        } else if (type === MSG.GESTURE_VALUE) {
            payload.domain = r.u8();
            if (payload.domain > 3) return null;
            payload.slot = r.u8();
            payload.paramIndex = r.u8();
            payload.value14 = r.u16();
            payload.revision = r.u16();
        } else if (type === MSG.GESTURE_END) {
            payload.domain = r.u8();
            if (payload.domain > 3) return null;
            payload.slot = r.u8();
            payload.paramIndex = r.u8();
            payload.finalValue14 = r.u16();
            flag = r.u8();
            if (flag !== 0 && flag !== 1) return null;
            payload.cancelled = flag === 1;
        } else if (type === MSG.ACTION) {
            payload.actionCode = r.u8();
            payload.slot = r.u8();
            payload.paramIndex = r.u8();
            payload.arg = r.i16();
            payload.targetId = r.str8();
        } else if (type === MSG.ACK) {
            payload.ackedSequence = r.u16();
            payload.ackedType = r.u8();
            if (payload.ackedType < 0x01 || payload.ackedType > 0x14) return null;
            payload.status = r.u8();
        } else if (type === MSG.NACK) {
            payload.nackedSequence = r.u16();
            payload.nackedTypeId = r.u8();
            payload.errorCode = r.u8();
            payload.detail = r.str8();
        } else if (type === MSG.PING) {
            payload.nonce = r.u32();
        } else if (type === MSG.PONG) {
            payload.nonce = r.u32();
            payload.uptimeMs = r.u32();
        } else if (type === MSG.GOODBYE) {
            payload.reason = r.u8();
        } else {
            return null;
        }
        return payload;
    }

    function encodeEnvelope(envelope) {
        var major = envelope.major === undefined ? PROTOCOL_MAJOR : envelope.major;
        var minor = envelope.minor === undefined ? PROTOCOL_MINOR : envelope.minor;
        var sessionId = envelope.sessionId || 0;
        var sequence = envelope.sequence || 0;
        var fragmentIndex = envelope.fragmentIndex || 0;
        var fragmentCount = envelope.fragmentCount === undefined ? 1 : envelope.fragmentCount;
        var w = new Writer();
        writeBody(w, envelope.type, envelope.payload || {});
        var body = w.bytes;
        if (body.length > MAX_BODY_BYTES) {
            throw new Error('Envelope body exceeds max 4084 bytes');
        }
        var out = [
            ((major & 0x0F) << 4) | (minor & 0x0F),
            envelope.type & 0xFF,
            (sessionId >>> 8) & 0xFF,
            sessionId & 0xFF,
            (sequence >>> 8) & 0xFF,
            sequence & 0xFF,
            fragmentIndex & 0xFF,
            fragmentCount & 0xFF,
            (body.length >>> 8) & 0xFF,
            body.length & 0xFF
        ];
        var i;
        for (i = 0; i < body.length; i++) {
            out.push(body[i]);
        }
        var crc = crc16CcittFalse(out, 0, out.length);
        out.push((crc >>> 8) & 0xFF, crc & 0xFF);
        return out;
    }

    function decodeEnvelope(bytes) {
        if (!bytes || bytes.length < HEADER_BYTES + CRC_BYTES) {
            return { ok: false, error: 'tooShort' };
        }
        if (bytes.length > MAX_ENVELOPE_BYTES) {
            return { ok: false, error: 'tooLarge' };
        }
        var bodyLength = ((bytes[8] & 0xFF) << 8) | (bytes[9] & 0xFF);
        if (HEADER_BYTES + bodyLength + CRC_BYTES !== bytes.length) {
            return { ok: false, error: 'invalidLength' };
        }
        var expectedCrc = crc16CcittFalse(bytes, 0, HEADER_BYTES + bodyLength);
        var actualCrc = ((bytes[HEADER_BYTES + bodyLength] & 0xFF) << 8) |
            (bytes[HEADER_BYTES + bodyLength + 1] & 0xFF);
        if (expectedCrc !== actualCrc) {
            return { ok: false, error: 'crcMismatch' };
        }
        var versionByte = bytes[0] & 0xFF;
        var major = (versionByte >>> 4) & 0x0F;
        var minor = versionByte & 0x0F;
        if (major !== PROTOCOL_MAJOR) {
            return { ok: false, error: 'unsupportedMajor', major: major, minor: minor };
        }
        var type = bytes[1] & 0xFF;
        if (type < 0x01 || type > 0x14) {
            return { ok: false, error: 'invalidType' };
        }
        var sessionId = ((bytes[2] & 0xFF) << 8) | (bytes[3] & 0xFF);
        var sequence = ((bytes[4] & 0xFF) << 8) | (bytes[5] & 0xFF);
        var fragmentIndex = bytes[6] & 0xFF;
        var fragmentCount = bytes[7] & 0xFF;
        if (fragmentCount < 1 || fragmentIndex >= fragmentCount) {
            return { ok: false, error: 'invalidFragment' };
        }
        var reader = new Reader(bytes, HEADER_BYTES, HEADER_BYTES + bodyLength);
        var payload = readBody(reader, type);
        if (reader.error) {
            return { ok: false, error: reader.error };
        }
        if (!payload || reader.offset !== reader.end) {
            return { ok: false, error: 'malformedBody' };
        }
        return {
            ok: true,
            envelope: {
                major: major,
                minor: minor,
                type: type,
                sessionId: sessionId,
                sequence: sequence,
                fragmentIndex: fragmentIndex,
                fragmentCount: fragmentCount,
                payload: payload
            }
        };
    }

    function pack9Bytes(bytes) {
        var symbols = [];
        var i, word;
        for (i = 0; i < FRAME_WIRE_BYTES; i += 3) {
            word = ((bytes[i] & 0xFF) << 16) | ((bytes[i + 1] & 0xFF) << 8) | (bytes[i + 2] & 0xFF);
            symbols.push((word >>> 18) & 0x3F, (word >>> 12) & 0x3F, (word >>> 6) & 0x3F, word & 0x3F);
        }
        return symbols;
    }

    function unpack12Symbols(symbols) {
        var bytes = [];
        var i, word;
        for (i = 0; i < SYMBOL_COUNT; i += 4) {
            word = ((symbols[i] & 0x3F) << 18) | ((symbols[i + 1] & 0x3F) << 12) |
                ((symbols[i + 2] & 0x3F) << 6) | (symbols[i + 3] & 0x3F);
            bytes.push((word >>> 16) & 0xFF, (word >>> 8) & 0xFF, word & 0xFF);
        }
        return bytes;
    }

    function buildCcUmp(channel, cc, value, group) {
        var g = group || 0;
        return (0x20B00000 | ((g & 0x0F) << 24) | ((channel & 0x0F) << 16) |
            ((cc & 0x7F) << 8) | (value & 0x7F)) >>> 0;
    }

    function encodeEnvelopeFrames(envelopeBytes, channel, startMarker, txTag3, group) {
        if (!envelopeBytes || envelopeBytes.length === 0 || envelopeBytes.length > MAX_ENVELOPE_BYTES) {
            throw new Error('Envelope length out of range');
        }
        var frames = [];
        var marker = startMarker & 0x7F;
        var tag = txTag3 & 0x07;
        var total = envelopeBytes.length;
        var offset, end, chunkLen, isFirst, isLast, frameBytes, i, symbols, phaseBit, umpFrame;

        for (offset = 0; offset < total; offset += FRAME_DATA_BYTES) {
            end = offset + FRAME_DATA_BYTES < total ? offset + FRAME_DATA_BYTES : total;
            chunkLen = end - offset;
            isFirst = offset === 0;
            isLast = end === total;
            frameBytes = [0, 0, 0, 0, 0, 0, 0, 0, 0];
            frameBytes[0] = (tag << 5) | (isLast ? 0x10 : 0) | (isFirst ? 0x08 : 0) | (chunkLen & 0x07);
            for (i = 0; i < chunkLen; i++) {
                frameBytes[1 + i] = envelopeBytes[offset + i] & 0xFF;
            }
            frameBytes[8] = crc8Atm(marker, frameBytes, 8);
            symbols = pack9Bytes(frameBytes);
            phaseBit = (marker & 1) << 6;
            umpFrame = [buildCcUmp(channel, BEGIN_CC, marker, group)];
            for (i = 0; i < SYMBOL_COUNT; i++) {
                umpFrame.push(buildCcUmp(channel, DATA_CC_MIN + i, symbols[i] | phaseBit, group));
            }
            umpFrame.push(buildCcUmp(channel, END_CC, marker, group));
            frames.push(umpFrame);
            marker = (marker + 1) & 0x7F;
        }
        return { frames: frames, nextMarker: marker };
    }

    function makeLaneReceiver(channel, group) {
        var state = {
            channel: channel,
            group: group || 0,
            activeMarker: -1,
            symbolCount: 0,
            symbols: [],
            assembling: false,
            assembly: [],
            activeTxTag3: 0
        };
        function abortAssembly() {
            state.assembling = false;
            state.assembly = [];
        }
        return {
            reset: function () {
                state.activeMarker = -1;
                state.symbolCount = 0;
                state.symbols = [];
                abortAssembly();
            },
            handleCc: function (cc, value) {
                var v = value & 0x7F;
                var idx, expected, count, fb, header, chunkLen, isFirst, isLast, txTag3, i, decoded, ackUmp;
                if (cc === FRAME_ACK_CC) return { kind: 'frame_acked', marker: v };
                if (cc === FRAME_NACK_CC) return { kind: 'frame_nacked', marker: v };
                if (cc === BEGIN_CC) {
                    state.activeMarker = v;
                    state.symbolCount = 0;
                    state.symbols = [];
                    return null;
                }
                if (cc >= DATA_CC_MIN && cc <= DATA_CC_MAX) {
                    if (state.activeMarker < 0) return null;
                    if ((v >>> 6) !== (state.activeMarker & 1)) return null;
                    idx = cc - DATA_CC_MIN;
                    if (state.symbols[idx] === undefined) state.symbolCount++;
                    state.symbols[idx] = v & 0x3F;
                    return null;
                }
                if (cc === END_CC) {
                    expected = state.activeMarker;
                    count = state.symbolCount;
                    state.activeMarker = -1;
                    state.symbolCount = 0;
                    if (expected !== v || count !== SYMBOL_COUNT) {
                        return { kind: 'link_nack', replyUmp: buildCcUmp(state.channel, FRAME_NACK_CC, v, state.group) };
                    }
                    fb = unpack12Symbols(state.symbols);
                    header = fb[0];
                    chunkLen = header & 0x07;
                    isFirst = (header & 0x08) !== 0;
                    isLast = (header & 0x10) !== 0;
                    txTag3 = (header >>> 5) & 0x07;
                    if (chunkLen > FRAME_DATA_BYTES || fb[8] !== crc8Atm(v, fb, 8)) {
                        abortAssembly();
                        return { kind: 'link_nack', replyUmp: buildCcUmp(state.channel, FRAME_NACK_CC, v, state.group) };
                    }
                    if (isFirst) {
                        state.assembling = true;
                        state.assembly = [];
                        state.activeTxTag3 = txTag3;
                    } else if (!state.assembling || txTag3 !== state.activeTxTag3) {
                        abortAssembly();
                        return { kind: 'link_nack', replyUmp: buildCcUmp(state.channel, FRAME_NACK_CC, v, state.group) };
                    }
                    if (state.assembly.length + chunkLen > MAX_ENVELOPE_BYTES) {
                        abortAssembly();
                        return { kind: 'link_nack', error: 'tooLarge', replyUmp: buildCcUmp(state.channel, FRAME_NACK_CC, v, state.group) };
                    }
                    for (i = 0; i < chunkLen; i++) {
                        state.assembly.push(fb[1 + i]);
                    }
                    ackUmp = buildCcUmp(state.channel, FRAME_ACK_CC, v, state.group);
                    if (!isLast) {
                        return { kind: 'link_ack', replyUmp: ackUmp };
                    }
                    decoded = decodeEnvelope(state.assembly);
                    abortAssembly();
                    if (!decoded.ok) {
                        return { kind: 'link_nack', error: decoded.error, replyUmp: buildCcUmp(state.channel, FRAME_NACK_CC, v, state.group) };
                    }
                    return { kind: 'envelope', envelope: decoded.envelope, ackUmp: ackUmp };
                }
                return null;
            }
        };
    }

    function makeHostSession(adapterName, hostVersion, capabilities) {
        var sessionId = 0;
        var nextSeq = 0;
        var dedupQueue = [];
        var dedupMap = {};
        var DEDUP_MAX = 128;

        function nextSequence() {
            var s = nextSeq;
            nextSeq = (nextSeq + 1) & 0xFFFF;
            return s;
        }
        function recordKey(key) {
            var old;
            if (dedupQueue.length >= DEDUP_MAX) {
                old = dedupQueue.shift();
                delete dedupMap[old];
            }
            dedupQueue.push(key);
            dedupMap[key] = true;
        }
        return {
            sessionId: function () { return sessionId; },
            handleEnvelope: function (envelope, nextAssignedSessionId) {
                var key, dup, replyType;
                if (envelope.type === MSG.HELLO) {
                    if (envelope.payload.clientMajor !== PROTOCOL_MAJOR) {
                        return {
                            accepted: false,
                            replyBytes: encodeEnvelope({
                                type: MSG.NACK,
                                sessionId: 0,
                                sequence: nextSequence(),
                                payload: {
                                    nackedSequence: envelope.sequence,
                                    nackedTypeId: MSG.HELLO,
                                    errorCode: ERR.UNSUPPORTED_MAJOR,
                                    detail: 'expected major 1'
                                }
                            })
                        };
                    }
                    sessionId = nextAssignedSessionId || 1;
                    nextSeq = 0;
                    dedupQueue = [];
                    dedupMap = {};
                    return {
                        accepted: true,
                        replyBytes: encodeEnvelope({
                            type: MSG.WELCOME,
                            sessionId: sessionId,
                            sequence: nextSequence(),
                            payload: {
                                hostMajor: PROTOCOL_MAJOR,
                                hostMinor: PROTOCOL_MINOR,
                                assignedSessionId: sessionId,
                                capabilities: capabilities,
                                adapterName: adapterName,
                                hostVersion: hostVersion
                            }
                        })
                    };
                }
                if (sessionId === 0 || envelope.sessionId !== sessionId) {
                    return { accepted: false, stale: true, replyBytes: null };
                }
                if (envelope.type === MSG.ACTION ||
                    envelope.type === MSG.GESTURE_BEGIN ||
                    envelope.type === MSG.GESTURE_END) {
                    key = sessionId + ':' + envelope.sequence;
                    dup = !!dedupMap[key];
                    if (!dup) recordKey(key);
                    replyType = MSG.ACK;
                    return {
                        accepted: true,
                        duplicate: dup,
                        replyBytes: encodeEnvelope({
                            type: replyType,
                            sessionId: sessionId,
                            sequence: nextSequence(),
                            payload: {
                                ackedSequence: envelope.sequence,
                                ackedType: envelope.type,
                                status: dup ? ACK_STATUS.DUPLICATE : ACK_STATUS.APPLIED
                            }
                        })
                    };
                }
                return { accepted: true, duplicate: false, replyBytes: null };
            }
        };
    }

    var api = {
        PROTOCOL_MAJOR: PROTOCOL_MAJOR,
        PROTOCOL_MINOR: PROTOCOL_MINOR,
        MAX_ENVELOPE_BYTES: MAX_ENVELOPE_BYTES,
        MAX_BODY_BYTES: MAX_BODY_BYTES,
        CONTROL_CHANNEL: CONTROL_CHANNEL,
        METADATA_CHANNEL: METADATA_CHANNEL,
        MSG: MSG,
        ERR: ERR,
        ACK_STATUS: ACK_STATUS,
        crc8Atm: crc8Atm,
        crc16CcittFalse: crc16CcittFalse,
        encodeUtf8: encodeUtf8,
        decodeUtf8: decodeUtf8,
        encodeEnvelope: encodeEnvelope,
        decodeEnvelope: decodeEnvelope,
        pack9Bytes: pack9Bytes,
        unpack12Symbols: unpack12Symbols,
        buildCcUmp: buildCcUmp,
        encodeEnvelopeFrames: encodeEnvelopeFrames,
        makeLaneReceiver: makeLaneReceiver,
        makeHostSession: makeHostSession
    };
    if (typeof module !== 'undefined' && module.exports) {
        module.exports = api;
    }
    if (root) {
        root.OmcHostCodecEs5 = api;
    }
}(typeof globalThis !== 'undefined' ? globalThis : this));
