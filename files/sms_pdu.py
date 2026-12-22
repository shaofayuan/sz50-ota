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

def decode_ud(ud, udl, dcs, udhi=0):
    """解码用户数据。
    ★ 2026-12-22 修「短信乱码」：原实现完全没处理 UDH（用户数据头）。
      多段长短信/带 UDH 的短信 fo 的 bit6(UDHI)=1，UD 开头是：
        <UDHL><UDH 内容...>   然后才是真正的文本。
      原代码把 UDH 当文本一起解码 → 1) 开头几个字节解成乱码
      2) UCS2 从**奇数偏移**开始 → 每个字符错位 1 字节
         （实测 "http" 被解成 "栀琀琀瀀"）。
      这里先把 UDH 剥离，再从正确偏移解码。
    """
    if udhi:
        # ud[0] = UDHL（UDH 总字节数），UDH 共 1+UDHL 字节
        if len(ud) >= 1:
            udhl = ud[0]
            _hdr = 1 + udhl
            ud = ud[_hdr:]
            # udl 是「含 UDH 的总长度」，文本长度 = udl - (1+UDHL)
            if udl:
                udl = udl - _hdr
                if udl < 0:
                    udl = 0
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


def parse_concat_hdr(ud, udhi):
    """★ 2026-12-22 长短信拼接：解析 UDH 里的 8-bit 参考号拼接 IE (IEI=0x00)
    或 16-bit 参考号拼接 IE (IEI=0x08)。
    返回 (ref, total, seq) 或 None。
      8-bit : IEI(00) LEN(03) REF(1) TOTAL(1) SEQ(1)
      16-bit: IEI(08) LEN(04) REF(2) TOTAL(1) SEQ(1)
    注意：这里读的是**原始** ud（未剥离），偏移从 ud[1] 开始（ud[0]=UDHL）。
    """
    if not udhi or len(ud) < 3:
        return None
    udhl = ud[0]
    if udhl < 3 or len(ud) < 1 + udhl:
        return None
    p = 1
    end = 1 + udhl
    while p + 1 < end:
        iei = ud[p]
        iel = ud[p + 1]
        body = ud[p + 2:p + 2 + iel]
        if iei == 0x00 and iel == 3 and len(body) == 3:
            return (body[0], body[1], body[2])
        if iei == 0x08 and iel == 4 and len(body) == 4:
            ref = (body[0] << 8) | body[1]
            return (ref, body[2], body[3])
        p += 2 + iel
    return None

def decode_one(pdu_hex, stat_num):
    b = bytearray(binascii.unhexlify(pdu_hex.strip()))
    i = 0
    smsc_len = b[i]; i += 1
    i += smsc_len  # 跳过 SMSC（含 tosca）
    fo = b[i]; i += 1
    mti = fo & 0x03
    udhi = (fo >> 6) & 0x01        # ★ UDHI：bit6=1 表示 UD 前有 UDH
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
        text = decode_ud(ud, udl, dcs, udhi)
        return peer, text, scts_str(scts), parse_concat_hdr(ud, udhi)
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
        text = decode_ud(ud, udl, dcs, udhi)
        return peer, text, "", parse_concat_hdr(ud, udhi)
    else:
        return "", "", "", None

def main():
    recs = []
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
            peer, text, tm, concat = decode_one(hexs, stat)
        except Exception as e:
            sys.stderr.write("decode err idx=%s: %s\n" % (idx, e))
            peer, text, tm, concat = "", "<decode error>", "", None
        recs.append([idx, box, st, peer, text, tm, concat])
        idx = None

    # ★★ 2026-12-22 长短信拼接：同一 (ref, total) 的多段合并成一条显示。
    #   合并文本 = 各段按 seq 排序后顺序拼接；index 用最小段号，
    #   box/state/peer/time 取第一段。缺段（已删）照样按现有顺序拼。
    groups = {}
    order = []
    for r in recs:
        c = r[6]
        if c is None:
            order.append(r)
            continue
        ref, total, seq = c
        key = (r[3], ref, total)
        if key not in groups:
            groups[key] = []
            order.append(key)
        groups[key].append(r)

    for item in order:
        if isinstance(item, list):
            out = u"\037".join([unicode(item[0]), unicode(item[1]), unicode(item[2]),
                                unicode(item[3]), unicode(item[4]), unicode(item[5]),
                                unicode(SLOT)])
            sys.stdout.write(out.encode("utf-8") + "\n")
            continue
        segs = sorted(groups[item], key=lambda x: x[6][2])
        text = u"".join(x[4] for x in segs)
        base = segs[0]
        out = u"\037".join([unicode(base[0]), unicode(base[1]), unicode(base[2]),
                            unicode(base[3]), unicode(text), unicode(base[5]),
                            unicode(SLOT)])
        sys.stdout.write(out.encode("utf-8") + "\n")

if __name__ == "__main__":
    main()
