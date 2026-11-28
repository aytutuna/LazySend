#!/usr/bin/env python3
"""Lists the DLLs a Windows binary imports and fails when one of them is the Visual C++ runtime, which a Store package
does not carry and a clean PC may not have.
Usage: check_pe_imports.py <dll> [<dll> ...]"""
import re
import struct
import sys

BANNED = re.compile(r"^(vcruntime|msvcp|vcomp|concrt|vccorlib)\d*", re.I)


def imports(path):
    data = open(path, "rb").read()
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    if data[pe:pe + 4] != b"PE\0\0":
        raise ValueError(f"{path} is not a PE file")
    sections_count = struct.unpack_from("<H", data, pe + 6)[0]
    optional_size = struct.unpack_from("<H", data, pe + 20)[0]
    optional = pe + 24
    magic = struct.unpack_from("<H", data, optional)[0]
    directory = optional + (112 if magic == 0x20B else 96)
    rva, _ = struct.unpack_from("<II", data, directory + 8)
    sections = []
    table = optional + optional_size
    for i in range(sections_count):
        virtual_size, virtual, raw_size, raw = struct.unpack_from("<IIII", data, table + 40 * i + 8)
        sections.append((virtual, max(virtual_size, raw_size), raw))

    def offset(address):
        for virtual, size, raw in sections:
            if virtual <= address < virtual + size:
                return address - virtual + raw
        raise ValueError(f"address {address:#x} is in no section")

    names = []
    position = offset(rva)
    while True:
        name_rva = struct.unpack_from("<I", data, position + 12)[0]
        if name_rva == 0:
            break
        start = offset(name_rva)
        names.append(data[start:data.index(b"\0", start)].decode("ascii"))
        position += 20
    return names


def main():
    failed = False
    for path in sys.argv[1:]:
        names = imports(path)
        print(path + ": " + ", ".join(names))
        for name in names:
            if BANNED.match(name):
                print(f"  {name} is the Visual C++ runtime", file=sys.stderr)
                failed = True
    sys.exit(1 if failed else 0)


main()
