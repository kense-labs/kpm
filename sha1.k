// SHA-1 and the WebSocket accept value. The runtime has no digest helper.

import std;

namespace kpm;

fn sha1_hex(msg: u8[:], out: u8[>..]&) {
    var raw: u8[>..] = [];
    sha1(msg, raw);
    out.clear();
    let hex = "0123456789abcdef";
    for i in raw.len {
        let b = raw[i] as i64;
        out.push(hex[(b >> 4) & 15]);
        out.push(hex[b & 15]);
    }
}

fn ws_accept(key: u8[:], out: u8[>..]&) {
    var msg: u8[>..] = [];
    msg.append(key);
    msg.append("258EAFA5-E914-47DA-95CA-C5AB0DC85B11");
    var raw: u8[>..] = [];
    sha1(msg, raw);
    base64_encode(raw, out);
}

fn base64_encode(raw: u8[:], out: u8[>..]&) {
    let alpha = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/";
    out.clear();
    var i = 0;
    while i + 2 < raw.len {
        let n = ((raw[i] as i64) << 16) | ((raw[i + 1] as i64) << 8) | (raw[i + 2] as i64);
        out.push(alpha[(n >> 18) & 63]);
        out.push(alpha[(n >> 12) & 63]);
        out.push(alpha[(n >> 6) & 63]);
        out.push(alpha[n & 63]);
        i += 3;
    }
    let rem = raw.len - i;
    if rem == 1 {
        let n = (raw[i] as i64) << 16;
        out.push(alpha[(n >> 18) & 63]);
        out.push(alpha[(n >> 12) & 63]);
        out.push('=');
        out.push('=');
    } else if rem == 2 {
        let n = ((raw[i] as i64) << 16) | ((raw[i + 1] as i64) << 8);
        out.push(alpha[(n >> 18) & 63]);
        out.push(alpha[(n >> 12) & 63]);
        out.push(alpha[(n >> 6) & 63]);
        out.push('=');
    }
}

fn sha1(msg: u8[:], out: u8[>..]&) {
    var h0: u32 = 0x67452301;
    var h1: u32 = 0xEFCDAB89;
    var h2: u32 = 0x98BADCFE;
    var h3: u32 = 0x10325476;
    var h4: u32 = 0xC3D2E1F0;
    var padded: u8[>..] = [];
    padded.append(msg);
    padded.push(0x80);
    let zeros = (64 - ((msg.len + 9) % 64)) % 64;
    var z = 0;
    while z < zeros {
        padded.push(0);
        z += 1;
    }
    var bits = msg.len * 8;
    var shift = 56;
    while shift >= 0 {
        padded.push(((bits >> shift) & 255) as u8);
        shift -= 8;
    }
    var off = 0;
    while off + 64 <= padded.len {
        var w: u32[80] = [0; 80];
        var t = 0;
        while t < 16 {
            let p = off + t * 4;
            w[t] = ((padded[p] as u32) << 24) | ((padded[p + 1] as u32) << 16) | ((padded[p + 2] as u32) << 8) | (padded[p + 3] as u32);
            t += 1;
        }
        while t < 80 {
            w[t] = rotl(w[t - 3] ^ w[t - 8] ^ w[t - 14] ^ w[t - 16], 1);
            t += 1;
        }
        var a = h0;
        var b = h1;
        var c = h2;
        var d = h3;
        var e = h4;
        t = 0;
        while t < 80 {
            var f: u32 = 0;
            var k: u32 = 0;
            if t < 20 {
                f = (b & c) | ((~b) & d);
                k = 0x5A827999;
            } else if t < 40 {
                f = b ^ c ^ d;
                k = 0x6ED9EBA1;
            } else if t < 60 {
                f = (b & c) | (b & d) | (c & d);
                k = 0x8F1BBCDC;
            } else {
                f = b ^ c ^ d;
                k = 0xCA62C1D6;
            }
            let temp = rotl(a, 5) + f + e + k + w[t];
            e = d;
            d = c;
            c = rotl(b, 30);
            b = a;
            a = temp;
            t += 1;
        }
        h0 = h0 + a;
        h1 = h1 + b;
        h2 = h2 + c;
        h3 = h3 + d;
        h4 = h4 + e;
        off += 64;
    }
    out.clear();
    sha1_push(out, h0);
    sha1_push(out, h1);
    sha1_push(out, h2);
    sha1_push(out, h3);
    sha1_push(out, h4);
}

fn sha1_push(out: u8[>..]&, v: u32) {
    out.push(((v >> 24) & 255) as u8);
    out.push(((v >> 16) & 255) as u8);
    out.push(((v >> 8) & 255) as u8);
    out.push((v & 255) as u8);
}
