import argparse
import json
import struct
import sys
from pathlib import Path

LOAD_BASE = 0x8C010000

MAIN_TABLE_FILE = 0x8FE00
MAIN_TABLE_VA = 0x8C09FE00
ORIG_LIMIT = 0x071C  # 1820

# 1ST_READ.BIN 内部未被引用的全零区域 (0x142084..0x143CF8, 7284 bytes)，避开 0x146084 之后的 .bss 清零区
RELOC_FILE = 0x142084
RELOC_SIZE = 0x143CF8 - RELOC_FILE
NEW_LIMIT = 2880  # 24 页 20x24 (76..99) 的容量上限，5760 bytes

LIMIT_SITES = [0x5C262, 0x5C5CA, 0x5C86A, 0x5D024, 0x5D602]
MAIN_PTR_SITE = 0x12FD18

# copy_save_comment (0x682B8..0x682C0, 0x6831C..0x68344) 原地补丁：
# 跳过 <...>，双字节字符原子拷贝不截断（最多 52 字节），始终补 '\0'
SAVE_COMMENT_PATCHES: dict[int, tuple[int, int, str]] = {
    0x682B8: (0x2FE6, 0xD117, 'mov.l @(0x17*4,pc), r1 (dst=0x8C29C892)'),
    0x682BA: (0xE734, 0x6713, 'mov r1, r7'),
    0x682BC: (0xDE16, 0x7732, 'add #50, r7 (stop when dst > start+50)'),
    0x682BE: (0xA03E, 0xA032, 'bra 0x68326 (loop)'),
    0x682C0: (0xE600, 0xE200, 'mov #0, r2 (NUL)'),
    0x6831C: (0x6544, 0x6044, 'skip_tag: mov.b @r4+, r0'),
    0x6831E: (0x635C, 0x2008, 'tst r0, r0'),
    0x68320: (0x2338, 0x890F, 'bt 0x68342 (done)'),
    0x68322: (0x8903, 0x883E, 'cmp/eq #62, r0 (>)'),
    0x68324: (0x605C, 0x8BFA, 'bf 0x6831C (skip_tag)'),
    0x68326: (0x883E, 0x6044, 'loop: mov.b @r4+, r0'),
    0x68328: (0x8BF8, 0x2008, 'tst r0, r0'),
    0x6832A: (0x6544, 0x890A, 'bt 0x68342 (done)'),
    0x6832C: (0x605C, 0x883C, 'cmp/eq #60, r0 (<)'),
    0x6832E: (0x883C, 0x89F5, 'bt 0x6831C (skip_tag)'),
    0x68330: (0x89F4, 0x4011, 'cmp/pz r0 (ASCII?)'),
    0x68332: (0x2E50, 0x8902, 'bt 0x6833A (write1)'),
    0x68334: (0x655C, 0x2100, 'mov.b r0, @r1 (lead)'),
    0x68336: (0x2558, 0x7101, 'add #1, r1'),
    0x68338: (0x8D03, 0x6044, 'mov.b @r4+, r0 (trail)'),
    0x6833A: (0x7E01, 0x2100, 'write1: mov.b r0, @r1'),
    0x6833C: (0x7601, 0x7101, 'add #1, r1'),
    0x6833E: (0x3673, 0x3176, 'cmp/hi r7, r1 (dst > start+50?)'),
    0x68340: (0x8BF3, 0x8BF1, 'bf 0x68326 (loop)'),
    0x68344: (0x6EF6, 0x2120, 'done delay: mov.b r2, @r1 (*dst=NUL)'),
}

# 字体描述符表 (0x13073C..0x130753)：统一所有字号档位 (16x20/18x22/20x24) 采样 20x24 贴图 (12x10, normal=page_20x24, face=33)
FONT_GRID_PATCHES: dict[int, tuple[int, int, str]] = {
    0x13073C: (16, 12, '16x20 cols -> 12'),
    0x13073E: (12, 10, '16x20 rows -> 10'),
    0x130740: (14, 12, '18x22 cols -> 12'),
    0x130742: (11, 10, '18x22 rows -> 10'),
}

FONT_PAGE_PATCHES: dict[int, tuple[int, int | None, str]] = {
    0x130748: (2, None, '16x20 normal page_start -> 20x24'),
    0x13074A: (14, 33, '16x20 face page_start -> 20x24_face'),
    0x13074C: (2, None, '18x22 normal page_start -> 20x24'),
    0x13074E: (14, 33, '18x22 face page_start -> 20x24_face'),
    0x130750: (17, None, '20x24 normal page_start -> 20x24'),
}

# 主对话渲染器 (0x5C8D8) 纹理采样单元格尺寸改 20x24
UV_CELL_PATCHES: dict[int, tuple[int, int, str]] = {
    0x5D1B0: (0x85F8, 0xE018, 'src_h: mov #24, r0'),
    0x5D1B8: (0x03FD, 0xE314, 'src_w: mov #20, r3'),
    0x5D1DE: (0x85FC, 0xE018, 'v_step: mov #24, r0'),
    0x5D1EE: (0x00FD, 0xE014, 'u_step: mov #20, r0'),
}

LIMIT_DESC = {
    0x5C262: 'func1 string->texture',
    0x5C5CA: 'func2 char->encoding',
    0x5C86A: 'func3 char->encoding var.',
    0x5D024: 'func4 large-page map',
    0x5D602: 'func5 wide-char map',
}


def require(condition: bool, message: str) -> None:
    if not condition:
        raise ValueError(message)


def apply_u16_patches(
    patched: bytearray,
    patches: dict[int, tuple[int, int, str]],
    tag: str,
) -> None:
    for off, (old_val, _, desc) in patches.items():
        cur = struct.unpack_from('<H', patched, off)[0]
        require(cur == old_val, f'Unexpected {desc} at 0x{off:05X}: 0x{cur:04X}')
    for off, (old_val, new_val, desc) in patches.items():
        struct.pack_into('<H', patched, off, new_val)
        print(f'  {tag:<5s} 0x{off:05X} ({desc}): 0x{old_val:04X} -> 0x{new_val:04X}')


def relocate_main_table(data: bytes, page_20x24: int = 57) -> bytes:
    patched = bytearray(data)
    table_bytes = ORIG_LIMIT * 2
    new_table_bytes = NEW_LIMIT * 2

    require(MAIN_TABLE_FILE + table_bytes <= len(data), 'Original main table is outside 1ST_READ.BIN')
    require(new_table_bytes <= RELOC_SIZE, f'New table ({new_table_bytes}B) exceeds free block ({RELOC_SIZE}B)')
    require(
        all(b == 0 for b in data[RELOC_FILE : RELOC_FILE + new_table_bytes]),
        f'Relocation target 0x{RELOC_FILE:05X} is not zero-filled',
    )

    old_main_ptr = struct.unpack_from('<I', data, MAIN_PTR_SITE)[0]
    require(
        old_main_ptr == MAIN_TABLE_VA,
        f'Unexpected main-font pointer at 0x{MAIN_PTR_SITE:05X}: 0x{old_main_ptr:08X}',
    )

    for off in LIMIT_SITES:
        old = struct.unpack_from('<H', data, off)[0]
        require(old == ORIG_LIMIT, f'Unexpected limit at 0x{off:05X}: 0x{old:04X}')

    for off, (old_page, _, desc) in FONT_PAGE_PATCHES.items():
        cur = struct.unpack_from('<H', data, off)[0]
        require(cur == old_page, f'Unexpected {desc} at 0x{off:05X}: {cur}')

    # 原表直接拷贝到重定位起始地址（不前置零填充，保持 0..1807 索引不变）
    orig_table = data[MAIN_TABLE_FILE : MAIN_TABLE_FILE + table_bytes]
    patched[RELOC_FILE : RELOC_FILE + table_bytes] = orig_table

    new_main_va = LOAD_BASE + RELOC_FILE
    struct.pack_into('<I', patched, MAIN_PTR_SITE, new_main_va)

    for off in LIMIT_SITES:
        struct.pack_into('<H', patched, off, NEW_LIMIT)

    for off, (_, fixed_page, _) in FONT_PAGE_PATCHES.items():
        new_page = page_20x24 if fixed_page is None else fixed_page
        struct.pack_into('<H', patched, off, new_page)

    require(
        bytes(patched[RELOC_FILE : RELOC_FILE + table_bytes]) == orig_table,
        'Copied main table verification failed',
    )
    require(
        struct.unpack_from('<I', patched, MAIN_PTR_SITE)[0] == new_main_va,
        'Patched main-font pointer verification failed',
    )
    for off in LIMIT_SITES:
        require(
            struct.unpack_from('<H', patched, off)[0] == NEW_LIMIT,
            f'Limit update failed at 0x{off:05X}',
        )

    print(f'  main ptr  0x{MAIN_PTR_SITE:05X}: 0x{MAIN_TABLE_VA:08X} -> 0x{new_main_va:08X} (file 0x{RELOC_FILE:05X})')
    for off in LIMIT_SITES:
        print(f'  limit 0x{off:05X} ({LIMIT_DESC.get(off, "?")}): 0x{ORIG_LIMIT:04X} -> 0x{NEW_LIMIT:04X} ({NEW_LIMIT})')
    for off, (old_page, fixed_page, desc) in FONT_PAGE_PATCHES.items():
        new_page = page_20x24 if fixed_page is None else fixed_page
        print(f'  font  0x{off:05X} ({desc}): {old_page} -> {new_page}')
    apply_u16_patches(patched, FONT_GRID_PATCHES, 'grid')
    apply_u16_patches(patched, UV_CELL_PATCHES, 'uv')
    apply_u16_patches(patched, SAVE_COMMENT_PATCHES, 'save')
    return bytes(patched)


def main() -> None:
    parser = argparse.ArgumentParser(description='Patch 1ST_READ.BIN font table and page starts')
    parser.add_argument('-i', '--input', required=True, help='Input 1ST_READ.BIN file')
    parser.add_argument('-o', '--output', required=True, help='Output 1ST_READ.BIN file')
    parser.add_argument('--page-20x24', type=int, default=None, help='Starting SYSPVR page for 20x24 font')
    parser.add_argument('--layout-meta', default=None, help='Path to layout_meta.json')
    args = parser.parse_args()

    in_path = Path(args.input)
    out_path = Path(args.output)
    if not in_path.exists():
        print(f'ERROR: {in_path} not found', file=sys.stderr)
        sys.exit(1)

    page_20x24 = 57
    if args.layout_meta:
        page_20x24 = int(json.loads(Path(args.layout_meta).read_text(encoding='utf-8'))['page_20x24'])
    if args.page_20x24 is not None:
        page_20x24 = args.page_20x24

    patched = relocate_main_table(in_path.read_bytes(), page_20x24=page_20x24)
    out_path.parent.mkdir(parents=True, exist_ok=True)
    out_path.write_bytes(patched)
    print(f'[patch] Wrote {out_path}')


if __name__ == '__main__':
    main()
