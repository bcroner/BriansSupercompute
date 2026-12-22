// SPDX-License-Identifier: AGPL-3.0-or-later
// Minimal ELF64 little-endian loader: PT_LOAD segments and the `tohost` symbol.
#pragma once
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <functional>
#include <string>
#include <vector>

namespace elf {

struct Image {
    uint64_t entry = 0, tohost = 0;
    struct Seg { uint64_t addr; std::vector<uint8_t> bytes; };
    std::vector<Seg> segs;
};

inline bool load(const std::string& path, Image& img) {
    std::FILE* f = std::fopen(path.c_str(), "rb");
    if (!f) return false;
    std::vector<uint8_t> d;
    uint8_t buf[65536];
    size_t n;
    while ((n = std::fread(buf, 1, sizeof buf, f)) > 0) d.insert(d.end(), buf, buf + n);
    std::fclose(f);
    if (d.size() < 64 || std::memcmp(d.data(), "\x7f" "ELF", 4) || d[4] != 2 || d[5] != 1) return false;
    auto u16 = [&](size_t o) { uint16_t v; std::memcpy(&v, &d[o], 2); return v; };
    auto u32 = [&](size_t o) { uint32_t v; std::memcpy(&v, &d[o], 4); return v; };
    auto u64 = [&](size_t o) { uint64_t v; std::memcpy(&v, &d[o], 8); return v; };
    img.entry = u64(24);
    uint64_t phoff = u64(32), shoff = u64(40);
    unsigned phnum = u16(56), shnum = u16(60);
    for (unsigned i = 0; i < phnum; i++) {
        size_t p = phoff + i * 56;
        if (u32(p) != 1) continue;                       // PT_LOAD
        uint64_t off = u64(p + 8), paddr = u64(p + 24), filesz = u64(p + 32), memsz = u64(p + 40);
        Image::Seg s{paddr, std::vector<uint8_t>(memsz, 0)};
        std::memcpy(s.bytes.data(), &d[off], filesz);
        img.segs.push_back(std::move(s));
    }
    for (unsigned i = 0; i < shnum; i++) {               // symbol table: find tohost
        size_t sh = shoff + i * 64;
        if (u32(sh + 4) != 2) continue;                  // SHT_SYMTAB
        uint64_t off = u64(sh + 24), size = u64(sh + 32), ent = u64(sh + 56);
        size_t strsh = shoff + u32(sh + 40) * 64;
        uint64_t stroff = u64(strsh + 24);
        for (uint64_t s = off; s + ent <= off + size; s += ent) {
            const char* name = reinterpret_cast<const char*>(&d[stroff + u32(s)]);
            if (!std::strcmp(name, "tohost")) img.tohost = u64(s + 8);
        }
    }
    return true;
}

}  // namespace elf
