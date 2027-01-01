// The frames of the bare-metal network test: byte 0 a type (0 data, 0xFF the
// last), bytes 1-2 a sequence number, the rest a pattern of the sequence.
#pragma once
static inline unsigned char net_pat(u64 seq, u64 i) { return (unsigned char)(seq * 31 + i * 7 + (i >> 8)); }
static inline u64 net_len(u64 seq) {            // 60 .. 1514, every alignment, the longest and the shortest
    if (seq == 3) return 1514;
    if (seq == 4) return 60;
    return 60 + (seq * 211) % 1455;
}
static inline void net_fill(unsigned char* f, u64 len, u64 seq) {
    f[0] = 0; f[1] = (unsigned char)seq; f[2] = (unsigned char)(seq >> 8);
    for (u64 i = 3; i < len; i++) f[i] = net_pat(seq, i);
}
static inline int net_pattern_ok(const unsigned char* f, u64 len, u64 seq) {
    if (len != net_len(seq) || f[0] != 0) return 0;
    for (u64 i = 3; i < len; i++) if (f[i] != net_pat(seq, i)) return 0;
    return 1;
}
