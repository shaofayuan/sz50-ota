#!/usr/bin/python
# -*- coding: utf-8 -*-
# sms_pdu.py - 解析 AT+CMGL=4 (PDU 模式) 的原始输出 -> \037 分隔字段
# 用法: /usr/bin/python /webui/sms_pdu.py <slot>
#   stdin: AT+CMGL=4 的原始回包（含 +CMGL: <idx>,<stat>,,<len> 行 + 下一行 PDU hex）
#   stdout: 每条一行, \037 分隔: index\037box\037state\037peer\037text\037time\037slot
#   诊断走 stderr（dev.cgi 已 2>/dev/null）。
# 支持 SMS-DELIVER(收) 与基本 SMS-SUBMIT(发) 的 7bit/8bit/UCS2 解码。
import sys, binascii

SLOT = sys.argv[1] if len(sys.argv) > 1 else "2"

# GSM 03.38 默认 7bit 字母表（128 项）
GSM7 = (u"@\u00a3$\u00a5\u00e8\u00e9\u00f9\u00ec"
        u"\u00f2\u00c7\n\u00d8\u00f8\r\u00c5\u00e5"
        u"\u0394_\u03a6\u0393\u039b\u03a9\u03a0\u03a8"
        u"\u03a3\u0398\u039e\u001b\u00c6\u00e6\u00df\u00c9"
        u" !\"#\u00a4%&'()*+,-./0123456789:;<=>?"
        u"\u00a1ABCDEFGHIJKLMNOPQRSTUVWXYZ\u00c4\u00d6\u00d1\u00dc\u00a7"
        u"\u00bfabcdefghijklmnopqrstuvwxyz\u00e4\u00f6\u00f1\u00fc\u00e0")

# GSM7 ESC (0x1B) 扩展字符集。2026-12-14 补：
# 旧实现直接丢掉 0x1B，导致 { } [ ] ~ ^ | 反斜杠 欧元符被解错（如 { 显示成 (）。
GSM7_EXT = {
    0x0A: u"\u000c", 0x14: u"^", 0x28: u"{", 0x29: u"}",
    0x2F: u"\\", 0x3C: u"[", 0x3D: u"~", 0x3E: u"]",
    0x40: u"|", 0x65: u"\u20ac",
}

STAT = {0: ("IN", "UNREAD"), 1: ("IN", "READ"),
        2: ("SENT", "UNSENT"), 3: ("SENT", "SENT")}

def swap_bcd(x):
    return (x & 0x0F) * 10 + ((x >> 4) & 0x0F)

def bcd_number(octets, ndigits, tosca):
    digits = ""
    for o in octets:
        lo = o & 0x0F
        hi = (o >> 4) & 0x0F
        if lo != 0x0F:
            digits += "%X" % lo
        if hi != 0x0F:
            digits += "%X" % hi
    digits = digits[:ndigits] if ndigits > 0 else digits
    ton = (tosca >> 4) & 0x07
    num = digits
    if ton == 1:  # international
        num = "+" + digits
    return num

def scts_str(t):
    try:
        yy = swap_bcd(t[0]); mo = swap_bcd(t[1]); dd = swap_bcd(t[2])
        hh = swap_bcd(t[3]); mi = swap_bcd(t[4]); ss = swap_bcd(t[5])
        tz = swap_bcd(t[6])
        if tz > 56:  # 负时区用 8bit 补码；正值范围 0..56 季度
            tz = -(256 - tz)
        return "%02d/%02d/%02d,%02d:%02d:%02d+%02d" % (yy, mo, dd, hh, mi, ss, tz)
    except Exception:
        return ""

def gsm7_unpack(data, udl):
    sept = []
    for k in range(udl):
        bitpos = k * 7
        bi = bitpos >> 3
        sh = bitpos & 7
        b1 = data[bi] if bi < len(data) else 0
        b2 = data[bi + 1] if bi + 1 < len(data) else 0
        s = ((b1 >> sh) | (b2 << (8 - sh))) & 0x7F
        sept.append(s)
    out = []
    i = 0
    while i < len(sept):
        s = sept[i]
        if s == 0x1B:                      # ESC: 下一字节按扩展表解
            i += 1
            if i < len(sept):
                out.append(GSM7_EXT.get(sept[i], u" "))
            i += 1
            continue
        out.append(GSM7[s] if s < len(GSM7) else u" ")
        i += 1
    return u"".join(out)

def dcs_alphabet(dcs):
    # 0=7bit, 1=8bit, 2=UCS2
    if (dcs & 0xC0) == 0x00:
        return (dcs >> 2) & 0x03
    if (dcs & 0xF0) == 0xF0:
        return (dcs >> 2) & 0x03
    if (dcs & 0xF0) in (0xC0, 0xD0, 0xE0):
        return 0
    return 0

def _to_bytes(seq):
    # py2: bytearray/序列 -> 原始字节 str
    return "".join(chr(x) for x in seq)

def decode_ud(ud, udl, dcs):
    a = dcs_alphabet(dcs)
    if a == 2:
        raw = _to_bytes(ud[:udl] if (udl and udl <= len(ud)) else ud)
        try:
            return raw.decode("utf-16-be")
        except Exception:
            return raw.decode("utf-16-be", "replace")
    if a == 1:
        raw = _to_bytes(ud[:udl] if (udl and udl <= len(ud)) else ud)
        try:
            return raw.decode("utf-8")
        except Exception:
            return raw.decode("latin-1", "replace")
    # 7bit
    return gsm7_unpack(ud, udl if udl else (len(ud) * 8 // 7))

def decode_one(pdu_hex, stat_num):
    b = bytearray(binascii.unhexlify(pdu_hex.strip()))
    i = 0
    smsc_len = b[i]; i += 1
    i += smsc_len  # 跳过 SMSC（含 tosca）
    fo = b[i]; i += 1
    mti = fo & 0x03
    if mti == 0:  # SMS-DELIVER
        oa_len = b[i]; i += 1
        tosca = b[i]; i += 1
        ab = (oa_len + 1) // 2
        peer = bcd_number(b[i:i + ab], oa_len, tosca); i += ab
        pid = b[i]; i += 1
        dcs = b[i]; i += 1
        scts = b[i:i + 7]; i += 7
        udl = b[i]; i += 1
        ud = b[i:]
        text = decode_ud(ud, udl, dcs)
        return peer, text, scts_str(scts)
    elif mti == 1:  # SMS-SUBMIT
        mr = b[i]; i += 1
        da_len = b[i]; i += 1
        toda = b[i]; i += 1
        ab = (da_len + 1) // 2
        peer = bcd_number(b[i:i + ab], da_len, toda); i += ab
        pid = b[i]; i += 1
        dcs = b[i]; i += 1
        # 跳过 VP（按 fo 的 VPF 位）
        vpf = (fo >> 3) & 0x03
        if vpf == 0:
            i += 7
        elif vpf == 1:
            i += 1
        elif vpf == 2:
            i += 1  # 相对时间 1 字节
        udl = b[i]; i += 1
        ud = b[i:]
        text = decode_ud(ud, udl, dcs)
        return peer, text, ""
    else:
        return "", "", ""

def main():
    raw = sys.stdin.read()
    lines = raw.replace("\r", "").split("\n")
    idx = None
    stat = 0
    for ln in lines:
        s = ln.strip()
        if not s:
            continue
        if s.startswith("+CMGL:"):
            # +CMGL: <idx>,<stat>,...
            rest = s[len("+CMGL:"):].strip()
            parts = rest.split(",")
            try:
                idx = parts[0].strip()
                stat = int(parts[1].strip())
            except Exception:
                idx = parts[0].strip() if parts else None
                stat = 0
            continue
        if s == "OK" or s == "ERROR" or s.startswith("+CMS ERROR") or s.startswith("+CME ERROR"):
            continue
        # 其余视为 PDU hex（若当前有 idx）
        hexs = "".join(ch for ch in s if ch in "0123456789abcdefABCDEF")
        if not hexs or idx is None:
            continue
        box, st = STAT.get(stat, ("IN", str(stat)))
        try:
            peer, text, tm = decode_one(hexs, stat)
        except Exception as e:
            sys.stderr.write("decode err idx=%s: %s\n" % (idx, e))
            peer, text, tm = "", "<decode error>", ""
        out = u"\037".join([unicode(idx), unicode(box), unicode(st),
                            unicode(peer), unicode(text), unicode(tm), unicode(SLOT)])
        sys.stdout.write(out.encode("utf-8") + "\n")
        idx = None

if __name__ == "__main__":
    main()
