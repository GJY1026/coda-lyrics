#!/usr/bin/env python3
# 向 Mach-O 注入 LC_LOAD_DYLIB（利用 header 与首个 section 之间的 padding）
import struct, sys, shutil, os

LC_LOAD_DYLIB = 0xC
LC_SEGMENT_64 = 0x19
LC_CODE_SIGNATURE = 0x1D

def inject(path, dylib_path):
    data = bytearray(open(path, 'rb').read())
    magic = struct.unpack_from('<I', data, 0)[0]
    if magic != 0xfeedfacf:
        sys.exit('仅支持 64-bit Mach-O')
    ncmds, sizeofcmds = struct.unpack_from('<II', data, 16)
    header_size = 32
    lc_end = header_size + sizeofcmds

    # 找 __TEXT 段第一个 section 的文件偏移（紧跟 load commands 的边界）
    first_sect = None
    off = header_size
    has_sig = False
    for _ in range(ncmds):
        cmd, csize = struct.unpack_from('<II', data, off)
        if cmd == LC_SEGMENT_64:
            segname = data[off + 8:off + 24].split(b'\x00')[0]
            nsects = struct.unpack_from('<I', data, off + 64)[0]
            if segname == b'__TEXT' and nsects > 0:
                first_sect = struct.unpack_from('<I', data, off + 72 + 48)[0]
        if cmd == LC_CODE_SIGNATURE:
            has_sig = True
        off += csize

    # 构造 LC_LOAD_DYLIB
    name = dylib_path.encode() + b'\x00'
    fixed = 24  # cmd(4)+cmdsize(4)+name.offset(4)+timestamp(4)+current(4)+compat(4)
    name_pad = (len(name) + 7) & ~7
    cmdsize = fixed + name_pad
    name_field = name + b'\x00' * (name_pad - len(name))

    gap = first_sect - lc_end
    if gap < cmdsize:
        sys.exit('间隙不足: 需要 %d, 可用 %d' % (cmdsize, gap))

    entry = struct.pack('<II', LC_LOAD_DYLIB, cmdsize)
    entry += struct.pack('<I', fixed)          # name offset
    entry += struct.pack('<I', 2)              # timestamp
    entry += struct.pack('<I', 0x10000)        # current version 1.0
    entry += struct.pack('<I', 0x10000)        # compat version 1.0
    entry += name_field

    data[lc_end:lc_end + cmdsize] = entry
    struct.pack_into('<I', data, 16, ncmds + 1)
    struct.pack_into('<I', data, 20, sizeofcmds + cmdsize)

    open(path, 'wb').write(data)
    print('注入成功: %s -> %s (cmdsize=%d, 旧签名=%s)' %
          (os.path.basename(path), dylib_path, cmdsize, has_sig))

if __name__ == '__main__':
    inject(sys.argv[1], sys.argv[2])
