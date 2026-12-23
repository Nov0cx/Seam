#!/usr/bin/env python3
"""
Generate Seam Vulkan bindings from Khronos vk.xml and video.xml.
License of this generator: Apache 2.0 (see LICENSE).
Generated files in modules/Vulkan/ use the zlib license (see LICENSE-ZLIB).

Usage:
    python tools/gen_vulkan.py [--vk-xml <path>] [--video-xml <path>] [--out <dir>]
"""

import argparse
import os
import re
import sys
import xml.etree.ElementTree as ET
from collections import OrderedDict

SEAM_KEYWORDS = {
    "if", "else", "then", "ifx", "for", "return", "defer", "errdefer",
    "or_return", "or_else", "or_break", "case", "break", "continue",
    "struct", "union", "enum", "enum_flags", "using", "cast", "xx",
    "null", "true", "false", "push_context", "operator", "context",
}

C_TO_SEAM_SCALARS = {
    "void": "void",
    "char": "u8",
    "float": "f32",
    "double": "f64",
    "int8_t": "s8",
    "uint8_t": "u8",
    "int16_t": "s16",
    "uint16_t": "u16",
    "int32_t": "s32",
    "uint32_t": "u32",
    "int64_t": "s64",
    "uint64_t": "u64",
    "size_t": "u64",
    "int": "s32",
    "unsigned int": "u32",
    "long": "s64",
    "unsigned long": "u64",
}

# External platform types referenced by vk.xml.
# Opaque C structs that only appear behind pointers are mapped to void so `*T` becomes `*void`,
# matching modules/Window native handles (Win32Handle, X11Handle, WaylandHandle) without casts.
OPAQUE_POINTER_TYPES = {
    "Display",
    "wl_display",
    "wl_surface",
    "xcb_connection_t",
    "IDirectFB",
    "IDirectFBSurface",
    "ANativeWindow",
    "AHardwareBuffer",
    "CAMetalLayer",
    "_screen_context",
    "_screen_window",
    "_screen_buffer",
    "ubm_device",
    "ubm_surface",
    "OHNativeWindow",
    "OHBufferHandle",
    "OH_NativeBuffer",
}

PLATFORM_SCALAR_TYPEDEFS = OrderedDict([
    # Win32
    ("HINSTANCE", "*void"),
    ("HWND", "*void"),
    ("HMONITOR", "*void"),
    ("HANDLE", "*void"),
    ("DWORD", "u32"),
    ("LPCWSTR", "*u16"),
    # X11 / XRandR
    ("VisualID", "u64"),
    ("Window", "u64"),
    ("RROutput", "u64"),
    # XCB
    ("xcb_visualid_t", "u32"),
    ("xcb_window_t", "u32"),
    # Apple / Metal
    ("MTLDevice_id", "*void"),
    ("MTLCommandQueue_id", "*void"),
    ("MTLBuffer_id", "*void"),
    ("MTLTexture_id", "*void"),
    ("MTLSharedEvent_id", "*void"),
    ("IOSurfaceRef", "*void"),
    # Fuchsia / GGP / NvSci
    ("zx_handle_t", "u32"),
    ("GgpStreamDescriptor", "u32"),
    ("GgpFrameToken", "u64"),
    ("NvSciSyncAttrList", "*void"),
    ("NvSciSyncObj", "*void"),
    ("NvSciSyncFence", "[6] u64"),
    ("NvSciBufAttrList", "*void"),
    ("NvSciBufObj", "*void"),
])

DISPATCHABLE_DEVICE_HANDLES = {
    "VkDevice",
    "VkQueue",
    "VkCommandBuffer",
    "VkExternalComputeQueueNV",
}

GLOBAL_COMMANDS = {
    "vkGetInstanceProcAddr",
    "vkEnumerateInstanceVersion",
    "vkEnumerateInstanceExtensionProperties",
    "vkEnumerateInstanceLayerProperties",
    "vkCreateInstance",
}


def is_vulkan_api(elem):
    api = elem.get("api")
    if not api:
        return True
    return "vulkan" in api.split(",")


def escape_ident(name):
    if name in SEAM_KEYWORDS:
        return name + "_"
    return name


def strip_comments_text(elem):
    parts = []
    if elem.text:
        parts.append(elem.text)
    for child in elem:
        if child.tag != "comment":
            parts.append("".join(child.itertext()))
        if child.tail:
            parts.append(child.tail)
    return "".join(parts)


def map_c_base_type(c_type):
    if c_type in C_TO_SEAM_SCALARS:
        return C_TO_SEAM_SCALARS[c_type]
    if c_type in OPAQUE_POINTER_TYPES:
        return "void"
    return c_type


def parse_c_type_and_name(elem, is_param=False):
    """Parse a <member> or <param> element into (name, seam_type, bitfield_width, array_dims)."""
    name_el = elem.find("name")
    type_el = elem.find("type")
    if name_el is None or type_el is None:
        return None

    name = escape_ident(name_el.text.strip())
    base_c_type = type_el.text.strip()
    seam_base = map_c_base_type(base_c_type)

    # Reconstruct text before <name> to count pointer stars.
    before_name = []
    if elem.text:
        before_name.append(elem.text)
    for child in elem:
        if child is name_el:
            break
        if child.tag == "comment":
            continue
        if child is type_el:
            if child.tail:
                before_name.append(child.tail)
        else:
            before_name.append("".join(child.itertext()))
            if child.tail:
                before_name.append(child.tail)
    ptr_text = "".join(before_name)
    ptr_count = ptr_text.count("*")

    # Reconstruct text after <name> for array dimensions and bitfields.
    after_name = []
    if name_el.tail:
        after_name.append(name_el.tail)
    seen_name = False
    for child in elem:
        if child is name_el:
            seen_name = True
            continue
        if not seen_name or child.tag == "comment":
            continue
        after_name.append("".join(child.itertext()))
        if child.tail:
            after_name.append(child.tail)
    suffix = "".join(after_name).strip()

    bitwidth = None
    if ":" in suffix:
        parts = suffix.split(":", 1)
        suffix = parts[0].strip()
        bitwidth = int(parts[1].strip())

    array_dims = re.findall(r"\[([^\]]+)\]", suffix)

    # Build Seam type string:
    # In C function parameters, `T arr[N]` decays to `*T` (and `T arr[N][M]` to `*[M] T`).
    if is_param and array_dims:
        if len(array_dims) == 1:
            seam_type = ("*" * (ptr_count + 1)) + seam_base
        else:
            inner = " ".join(f"[{d.strip()}]" for d in array_dims[1:])
            seam_type = ("*" * (ptr_count + 1)) + f"{inner} {seam_base}"
    else:
        t = ("*" * ptr_count) + seam_base
        if array_dims:
            dims_str = " ".join(f"[{d.strip()}]" for d in array_dims)
            seam_type = f"{dims_str} {t}"
        else:
            seam_type = t

    return name, seam_type, bitwidth, array_dims, base_c_type


def convert_c_constant_expr(val_str, c_type=None):
    s = val_str.strip()
    if s == "(~0U)":
        return "cast(u32) 0xFFFF_FFFF"
    if s == "(~1U)":
        return "cast(u32) 0xFFFF_FFFE"
    if s == "(~2U)":
        return "cast(u32) 0xFFFF_FFFD"
    if s == "(~0ULL)":
        return "cast(u64) 0xFFFF_FFFF_FFFF_FFFF"
    if s.endswith("F") or s.endswith("f"):
        return f"cast(f32) {s[:-1]}"
    if s.endswith("ULL"):
        return f"cast(u64) {s[:-3]}"
    if s.endswith("U"):
        return f"cast(u32) {s[:-1]}"
    if c_type == "uint32_t":
        return f"cast(u32) {s}"
    if c_type == "uint64_t":
        return f"cast(u64) {s}"
    if c_type == "float":
        return f"cast(f32) {s}"
    return s


def parse_video_xml(video_path):
    """Parse Khronos video.xml into constants, enums, and structs."""
    tree = ET.parse(video_path)
    root = tree.getroot()

    constants = OrderedDict()
    enums = OrderedDict()
    structs = OrderedDict()

    # Collect video version defines
    for t in root.findall("types/type"):
        if t.get("category") != "define":
            continue
        txt = strip_comments_text(t)
        m = re.search(
            r"#define\s+(VK_STD_VULKAN_VIDEO_CODEC_\w+)\s+VK_MAKE_VIDEO_STD_VERSION\((\d+),\s*(\d+),\s*(\d+)\)",
            txt,
        )
        if m:
            cname, maj, min_, pat = m.group(1), int(m.group(2)), int(m.group(3)), int(m.group(4))
            val = (maj << 22) | (min_ << 12) | pat
            constants[cname] = f"cast(u32) {val}"

    # Collect extension constants
    for ext in root.findall("extensions/extension"):
        for req in ext.findall("require"):
            for e in req.findall("enum"):
                ename = e.get("name")
                val = e.get("value")
                if ename and val is not None:
                    if val.startswith('"') and val.endswith('"'):
                        constants[ename] = val
                    elif val.startswith("&quot;"):
                        constants[ename] = val.replace("&quot;", '"')
                    else:
                        constants[ename] = convert_c_constant_expr(val)

    # Collect enums
    for eb in root.findall("enums"):
        ename = eb.get("name")
        if not ename:
            continue
        members = OrderedDict()
        for e in eb.findall("enum"):
            mname = e.get("name")
            if e.get("alias"):
                members[mname] = ("alias", e.get("alias"))
            elif e.get("value") is not None:
                members[mname] = ("value", e.get("value"))
        enums[ename] = members

    # Collect structs
    for t in root.findall("types/type"):
        if t.get("category") != "struct":
            continue
        sname = t.get("name")
        fields = []
        for m in t.findall("member"):
            parsed = parse_c_type_and_name(m, is_param=False)
            if parsed:
                fields.append(parsed)
        structs[sname] = fields

    return constants, enums, structs


def emit_video_sm(constants, enums, structs, out_path):
    lines = [
        "// Vulkan Video codec standard types, generated from Khronos video.xml (zlib license, see LICENSE-ZLIB).",
        "",
    ]

    for cname, cval in constants.items():
        lines.append(f"{cname} :: {cval};")
    lines.append("")

    for ename, members in enums.items():
        lines.append(f"{ename} :: enum s32 {{")
        # Emit non-aliases first, then aliases
        non_aliases = [(k, v) for k, v in members.items() if v[0] != "alias"]
        aliases = [(k, v) for k, v in members.items() if v[0] == "alias"]
        for mname, (_, val) in non_aliases:
            lines.append(f"    {mname} :: {val};")
        for mname, (_, target) in aliases:
            lines.append(f"    {mname} :: {target};")
        lines.append("}")
        lines.append("")

    for sname, fields in structs.items():
        lines.append(f"{sname} :: struct #c_layout {{")
        for fname, ftype, bitwidth, _, _ in fields:
            if bitwidth is not None:
                lines.append(f"    {fname}: {ftype} #bits {bitwidth};")
            else:
                lines.append(f"    {fname}: {ftype};")
        lines.append("}")
        lines.append("")

    with open(out_path, "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(lines))


def parse_funcpointer(t_elem):
    """Parse a <type category="funcpointer"> element into (name, Seam #type string)."""
    proto = t_elem.find("proto")
    if proto is not None:
        # New-style structured funcpointer in vk.xml 1.4
        ret_type_el = proto.find("type")
        name_el = proto.find("name")
        fname = name_el.text.strip()
        ret_base = map_c_base_type(ret_type_el.text.strip())
        # Count pointers in proto before <name>
        proto_before = []
        if proto.text:
            proto_before.append(proto.text)
        for ch in proto:
            if ch is name_el:
                break
            if ch is ret_type_el:
                if ch.tail:
                    proto_before.append(ch.tail)
            else:
                proto_before.append("".join(ch.itertext()))
                if ch.tail:
                    proto_before.append(ch.tail)
        ret_ptrs = "".join(proto_before).count("*")
        ret_seam = ("*" * ret_ptrs) + ret_base

        params = []
        for p in t_elem.findall("param"):
            parsed = parse_c_type_and_name(p, is_param=True)
            if parsed:
                pname, ptype, _, _, _ = parsed
                params.append(f"{pname}: {ptype}")
        params_str = ", ".join(params)
        if ret_seam == "void":
            return fname, f"#type ({params_str}) #c_call"
        return fname, f"#type ({params_str}) -> {ret_seam} #c_call"

    # Legacy raw-C funcpointer fallback
    name_el = t_elem.find("name")
    fname = name_el.text.strip()
    if fname == "PFN_vkVoidFunction":
        return fname, "#type () #c_call"
    return fname, "#type () #c_call"


def generate_vulkan(vk_xml_path, video_xml_path, out_dir):
    os.makedirs(out_dir, exist_ok=True)

    # 1. Parse and emit video.sm
    vid_consts, vid_enums, vid_structs = parse_video_xml(video_xml_path)
    emit_video_sm(vid_consts, vid_enums, vid_structs, os.path.join(out_dir, "video.sm"))

    # 2. Parse vk.xml
    tree = ET.parse(vk_xml_path)
    root = tree.getroot()

    # Extract VK_HEADER_VERSION
    header_version = 0
    for t in root.findall("types/type"):
        if t.get("category") == "define" and is_vulkan_api(t):
            name_el = t.find("name")
            if name_el is not None and name_el.text == "VK_HEADER_VERSION":
                txt = strip_comments_text(t)
                m = re.search(r"VK_HEADER_VERSION\s+(\d+)", txt)
                if m:
                    header_version = int(m.group(1))
                    break

    # Collect API Constants
    api_constants = OrderedDict()
    api_constant_aliases = OrderedDict()
    for eb in root.findall("enums"):
        if eb.get("name") == "API Constants":
            for e in eb.findall("enum"):
                if not is_vulkan_api(e):
                    continue
                cname = e.get("name")
                if e.get("alias"):
                    api_constant_aliases[cname] = e.get("alias")
                elif e.get("value") is not None:
                    api_constants[cname] = convert_c_constant_expr(e.get("value"), e.get("type"))

    # Collect all <enums> blocks (type="enum" and type="bitmask")
    enum_blocks = OrderedDict()  # name -> {"kind": "enum"|"bitmask", "bitwidth": 32|64, "members": OrderedDict}
    for eb in root.findall("enums"):
        etype = eb.get("type")
        if etype not in ("enum", "bitmask"):
            continue
        ename = eb.get("name")
        bitwidth = int(eb.get("bitwidth", "32"))
        members = OrderedDict()
        for e in eb.findall("enum"):
            if not is_vulkan_api(e):
                continue
            mname = e.get("name")
            if e.get("alias"):
                members[mname] = ("alias", e.get("alias"))
            elif e.get("bitpos") is not None:
                members[mname] = ("bitpos", int(e.get("bitpos")))
            elif e.get("value") is not None:
                members[mname] = ("value", e.get("value"))
        enum_blocks[ename] = {"kind": etype, "bitwidth": bitwidth, "members": members}

    # Collect active features and extensions
    ext_constants = OrderedDict()
    ext_constant_aliases = OrderedDict()

    def process_require_enums(req_elem, default_extnumber=None):
        for e in req_elem.findall("enum"):
            if not is_vulkan_api(e):
                continue
            mname = e.get("name")
            extends = e.get("extends")
            if extends:
                if extends not in enum_blocks:
                    continue
                blk = enum_blocks[extends]
                if mname in blk["members"]:
                    continue
                if e.get("alias"):
                    blk["members"][mname] = ("alias", e.get("alias"))
                elif e.get("bitpos") is not None:
                    blk["members"][mname] = ("bitpos", int(e.get("bitpos")))
                elif e.get("offset") is not None:
                    extnum = int(e.get("extnumber", default_extnumber))
                    offset = int(e.get("offset"))
                    val = 1000000000 + (extnum - 1) * 1000 + offset
                    if e.get("dir") == "-":
                        val = -val
                    blk["members"][mname] = ("value", str(val))
                elif e.get("value") is not None:
                    blk["members"][mname] = ("value", e.get("value"))
            else:
                # Top-level extension constant (spec version, extension name, etc.)
                if mname in api_constants or mname in api_constant_aliases:
                    continue
                if e.get("alias"):
                    ext_constant_aliases[mname] = e.get("alias")
                elif e.get("value") is not None:
                    raw = e.get("value").strip()
                    if raw.startswith('"') and raw.endswith('"'):
                        ext_constants[mname] = raw
                    elif raw.startswith("&quot;"):
                        ext_constants[mname] = raw.replace("&quot;", '"')
                    else:
                        ext_constants[mname] = convert_c_constant_expr(raw)

    # Process features (VK_VERSION_1_0 .. 1_4, VK_BASE/COMPUTE/GRAPHICS_VERSION_*)
    active_commands = set()
    active_types = set()

    for feat in root.findall("feature"):
        if not is_vulkan_api(feat):
            continue
        for req in feat.findall("require"):
            if not is_vulkan_api(req):
                continue
            process_require_enums(req)
            for c in req.findall("command"):
                active_commands.add(c.get("name"))
            for t in req.findall("type"):
                active_types.add(t.get("name"))

    # Process active Vulkan extensions (skip disabled and vulkansc-only)
    for ext in root.findall("extensions/extension"):
        supported = ext.get("supported", "")
        if "vulkan" not in supported.split(","):
            continue
        extnum = int(ext.get("number"))
        for req in ext.findall("require"):
            if not is_vulkan_api(req):
                continue
            process_require_enums(req, default_extnumber=extnum)
            for c in req.findall("command"):
                active_commands.add(c.get("name"))
            for t in req.findall("type"):
                active_types.add(t.get("name"))

    # Collect handles, bitmasks, enum aliases, funcpointers, structs, unions
    handles = OrderedDict()       # name -> ("dispatchable"|"non_dispatchable"|"alias", target)
    bitmask_types = OrderedDict() # name -> ("alias", target) | ("def", base_flags, flag_bits_name)
    enum_aliases = OrderedDict()  # name -> target
    funcpointers = OrderedDict()  # name -> seam_type_str
    structs = OrderedDict()       # name -> ("alias", target) | ("struct"|"union", [fields])

    for t in root.findall("types/type"):
        if not is_vulkan_api(t):
            continue
        cat = t.get("category")

        if cat == "handle":
            if t.get("alias"):
                handles[t.get("name")] = ("alias", t.get("alias"))
            else:
                hname = t.find("name").text.strip()
                htype = t.find("type").text.strip()
                kind = "dispatchable" if htype == "VK_DEFINE_HANDLE" else "non_dispatchable"
                handles[hname] = (kind, None)

        elif cat == "bitmask":
            if t.get("alias"):
                bitmask_types[t.get("name")] = ("alias", t.get("alias"))
            else:
                bname = t.find("name").text.strip()
                btype = t.find("type").text.strip()  # VkFlags or VkFlags64
                fb = t.get("requires") or t.get("bitvalues")
                bitmask_types[bname] = ("def", btype, fb)

        elif cat == "enum":
            if t.get("alias"):
                enum_aliases[t.get("name")] = t.get("alias")

        elif cat == "funcpointer":
            fname, ftype = parse_funcpointer(t)
            funcpointers[fname] = ftype

        elif cat in ("struct", "union"):
            sname = t.get("name")
            if t.get("alias"):
                structs[sname] = ("alias", t.get("alias"))
            else:
                fields = []
                for m in t.findall("member"):
                    if not is_vulkan_api(m):
                        continue
                    parsed = parse_c_type_and_name(m, is_param=False)
                    if parsed:
                        s_type_val = None
                        if parsed[0] == "sType" and m.get("values"):
                            vals = m.get("values").split(",")
                            if len(vals) == 1 and vals[0] in enum_blocks["VkStructureType"]["members"]:
                                s_type_val = vals[0]
                        fields.append((parsed, s_type_val))
                structs[sname] = (cat, fields)

    # Determine which FlagBits enums are non-empty (empty ones become aliases to VkFlags / VkFlags64)
    non_empty_flag_bits = set()
    for ename, blk in enum_blocks.items():
        if blk["kind"] == "bitmask" and len(blk["members"]) > 0:
            non_empty_flag_bits.add(ename)

    # Track all bitmask enum_flags names so struct bitfields can use u32 instead of enum_flags
    enum_flags_names = set(non_empty_flag_bits)
    for bname, info in bitmask_types.items():
        if info[0] == "def" and info[2] in non_empty_flag_bits:
            enum_flags_names.add(bname)
    for bname, info in bitmask_types.items():
        if info[0] == "alias" and info[1] in enum_flags_names:
            enum_flags_names.add(bname)

    # Collect commands
    commands = OrderedDict()  # name -> ("alias", target) | ("cmd", ret_seam, [(pname, ptype, base_c_type)])
    for c in root.findall("commands/command"):
        if not is_vulkan_api(c):
            continue
        if c.get("alias"):
            cname = c.get("name")
            if cname not in active_commands:
                continue
            commands[cname] = ("alias", c.get("alias"))
            continue

        proto = c.find("proto")
        if proto is None:
            continue
        cname = proto.find("name").text.strip()
        if cname not in active_commands:
            continue
        ret_type_el = proto.find("type")
        ret_base = map_c_base_type(ret_type_el.text.strip())
        # Check for pointer in proto
        proto_before = []
        if proto.text:
            proto_before.append(proto.text)
        for ch in proto:
            if ch.tag == "name":
                break
            if ch is ret_type_el:
                if ch.tail:
                    proto_before.append(ch.tail)
            else:
                proto_before.append("".join(ch.itertext()))
                if ch.tail:
                    proto_before.append(ch.tail)
        ret_ptrs = "".join(proto_before).count("*")
        ret_seam = ("*" * ret_ptrs) + ret_base

        params = []
        for p in c.findall("param"):
            if not is_vulkan_api(p):
                continue
            parsed = parse_c_type_and_name(p, is_param=True)
            if parsed:
                pname, ptype, _, _, base_c_type = parsed
                params.append((pname, ptype, base_c_type))
        commands[cname] = ("cmd", ret_seam, params)

    # =========================================================================
    # Emit constants.sm
    # =========================================================================
    c_lines = [
        "// Vulkan 1.4 API and extension constants, generated from Khronos vk.xml (zlib license, see LICENSE-ZLIB).",
        "",
        f"VK_HEADER_VERSION :: cast(u32) {header_version};",
        "VK_HEADER_VERSION_COMPLETE :: (cast(u32) 0 << 29) | (cast(u32) 1 << 22) | (cast(u32) 4 << 12) | VK_HEADER_VERSION;",
        "",
        "VK_API_VERSION_1_0 :: (cast(u32) 0 << 29) | (cast(u32) 1 << 22) | (cast(u32) 0 << 12) | 0;",
        "VK_API_VERSION_1_1 :: (cast(u32) 0 << 29) | (cast(u32) 1 << 22) | (cast(u32) 1 << 12) | 0;",
        "VK_API_VERSION_1_2 :: (cast(u32) 0 << 29) | (cast(u32) 1 << 22) | (cast(u32) 2 << 12) | 0;",
        "VK_API_VERSION_1_3 :: (cast(u32) 0 << 29) | (cast(u32) 1 << 22) | (cast(u32) 3 << 12) | 0;",
        "VK_API_VERSION_1_4 :: (cast(u32) 0 << 29) | (cast(u32) 1 << 22) | (cast(u32) 4 << 12) | 0;",
        "",
        "VK_NULL_HANDLE :: 0;",
        "",
    ]
    for cname, cval in api_constants.items():
        c_lines.append(f"{cname} :: {cval};")
    for cname, target in api_constant_aliases.items():
        c_lines.append(f"{cname} :: {target};")
    c_lines.append("")
    for cname, cval in ext_constants.items():
        c_lines.append(f"{cname} :: {cval};")
    for cname, target in ext_constant_aliases.items():
        if target in ext_constants or target in api_constants or target in ext_constant_aliases:
            c_lines.append(f"{cname} :: {target};")
    c_lines.append("")

    with open(os.path.join(out_dir, "constants.sm"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(c_lines))

    # =========================================================================
    # Emit handles.sm
    # =========================================================================
    h_lines = [
        "// Vulkan base types, platform types, and handles, generated from Khronos vk.xml (zlib license, see LICENSE-ZLIB).",
        "",
        "VkBool32          :: u32;",
        "VkDeviceSize      :: u64;",
        "VkDeviceAddress   :: u64;",
        "VkSampleMask      :: u32;",
        "VkFlags           :: u32;",
        "VkFlags64         :: u64;",
        "VkRemoteAddressNV :: *void;",
        "",
        "// Platform types for WSI and external memory/sync extensions.",
    ]
    for pname, ptype in PLATFORM_SCALAR_TYPEDEFS.items():
        h_lines.append(f"{pname} :: {ptype};")
    h_lines.append("")
    h_lines.append("SECURITY_ATTRIBUTES :: struct #c_layout {")
    h_lines.append("    nLength:              u32;")
    h_lines.append("    lpSecurityDescriptor: *void;")
    h_lines.append("    bInheritHandle:       s32;")
    h_lines.append("}")
    h_lines.append("")
    h_lines.append("// Vulkan handles (dispatchable: *void, non-dispatchable: u64).")
    for hname, (kind, target) in handles.items():
        if kind == "dispatchable":
            h_lines.append(f"{hname} :: #type,distinct *void;")
        elif kind == "non_dispatchable":
            h_lines.append(f"{hname} :: #type,distinct u64;")
        elif kind == "alias":
            h_lines.append(f"{hname} :: {target};")
    h_lines.append("")

    with open(os.path.join(out_dir, "handles.sm"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(h_lines))

    # =========================================================================
    # Emit enums.sm
    # =========================================================================
    e_lines = [
        "// Vulkan enums and bitmask flags, generated from Khronos vk.xml (zlib license, see LICENSE-ZLIB).",
        "",
    ]

    for ename, blk in enum_blocks.items():
        kind = blk["kind"]
        bitwidth = blk["bitwidth"]
        members = blk["members"]

        if kind == "bitmask" and len(members) == 0:
            base = "VkFlags64" if bitwidth == 64 else "VkFlags"
            e_lines.append(f"{ename} :: {base};")
            e_lines.append("")
            continue

        if kind == "enum":
            e_lines.append(f"{ename} :: enum s32 {{")
        else:
            backing = "u64" if bitwidth == 64 else "u32"
            e_lines.append(f"{ename} :: enum_flags {backing} {{")

        # Separate concrete values from aliases and resolve alias chains in topological order.
        emitted = set()
        concrete = [(k, v) for k, v in members.items() if v[0] != "alias"]
        aliases = [(k, v) for k, v in members.items() if v[0] == "alias"]

        for mname, (mkind, mval) in concrete:
            if mkind == "bitpos":
                if bitwidth == 64:
                    e_lines.append(f"    {mname} :: cast(u64) 1 << {mval};")
                else:
                    e_lines.append(f"    {mname} :: cast(u32) 1 << {mval};")
            else:
                e_lines.append(f"    {mname} :: {mval};")
            emitted.add(mname)

        # Iteratively emit aliases once their targets are emitted.
        pending = list(aliases)
        while pending:
            next_pending = []
            progressed = False
            for mname, (_, target) in pending:
                if target in emitted:
                    e_lines.append(f"    {mname} :: {target};")
                    emitted.add(mname)
                    progressed = True
                else:
                    next_pending.append((mname, ("alias", target)))
            if not progressed:
                # Skip dangling aliases (e.g. aliases targeting disabled/vulkansc-only values).
                break
            pending = next_pending

        e_lines.append("}")
        e_lines.append("")

    # Emit enum aliases
    for aname, target in enum_aliases.items():
        if target in enum_blocks or target in enum_aliases:
            e_lines.append(f"{aname} :: {target};")
    e_lines.append("")

    # Emit bitmask Vk*Flags typedefs
    for bname, info in bitmask_types.items():
        if info[0] == "alias":
            if info[1] in bitmask_types:
                e_lines.append(f"{bname} :: {info[1]};")
        else:
            _, btype, fb = info
            if fb and fb in non_empty_flag_bits:
                e_lines.append(f"{bname} :: {fb};")
            else:
                e_lines.append(f"{bname} :: {btype};")
    e_lines.append("")

    with open(os.path.join(out_dir, "enums.sm"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(e_lines))

    # =========================================================================
    # Emit structs.sm
    # =========================================================================
    s_lines = [
        "// Vulkan callback types, structs, and unions, generated from Khronos vk.xml (zlib license, see LICENSE-ZLIB).",
        "",
    ]

    for fname, ftype in funcpointers.items():
        s_lines.append(f"{fname} :: {ftype};")
    s_lines.append("")

    for sname, info in structs.items():
        if info[0] == "alias":
            s_lines.append(f"{sname} :: {info[1]};")
            s_lines.append("")
            continue

        cat, fields = info
        if cat == "union":
            s_lines.append(f"{sname} :: union {{")
        else:
            s_lines.append(f"{sname} :: struct #c_layout {{")

        for (fname, ftype, bitwidth, _, base_c_type), s_type_val in fields:
            if bitwidth is not None:
                # Seam #bits requires an integer type (not enum_flags).
                bf_type = "u32" if ftype in enum_flags_names else ftype
                s_lines.append(f"    {fname}: {bf_type} #bits {bitwidth};")
            elif s_type_val is not None:
                s_lines.append(f"    {fname}: {ftype} = .{s_type_val};")
            else:
                s_lines.append(f"    {fname}: {ftype};")

        s_lines.append("}")
        s_lines.append("")

    with open(os.path.join(out_dir, "structs.sm"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(s_lines))

    # =========================================================================
    # Emit commands.sm
    # =========================================================================
    cmd_lines = [
        "// Vulkan command function pointers and dynamic loaders, generated from Khronos vk.xml (zlib license, see LICENSE-ZLIB).",
        "",
    ]

    # Classify commands into global, instance, device
    global_cmds = []
    instance_cmds = []
    device_cmds = []

    def resolve_cmd(cname):
        cur = cname
        seen = set()
        while cur in commands and commands[cur][0] == "alias":
            if cur in seen:
                return None
            seen.add(cur)
            cur = commands[cur][1]
        return commands.get(cur)

    for cname, info in commands.items():
        if info[0] == "alias":
            target = info[1]
            if target not in commands:
                continue
            cmd_lines.append(f"PFN_{cname} :: PFN_{target};")
        else:
            _, ret_seam, params = info
            params_str = ", ".join(f"{p[0]}: {p[1]}" for p in params)
            if ret_seam == "void":
                cmd_lines.append(f"PFN_{cname} :: #type ({params_str}) #c_call;")
            else:
                cmd_lines.append(f"PFN_{cname} :: #type ({params_str}) -> {ret_seam} #c_call;")

        # Classify
        resolved = resolve_cmd(cname)
        if resolved is None or resolved[0] != "cmd":
            continue
        params = resolved[2]
        if cname in GLOBAL_COMMANDS:
            global_cmds.append(cname)
        elif cname == "vkGetDeviceProcAddr":
            instance_cmds.append(cname)
        elif params and params[0][2] in DISPATCHABLE_DEVICE_HANDLES:
            device_cmds.append(cname)
        else:
            instance_cmds.append(cname)

    cmd_lines.append("")
    cmd_lines.append("// Global command function pointers (populated by loadLibrary / loadGlobalProcs / loadInstanceProcs / loadDeviceProcs).")
    for cname, info in commands.items():
        if info[0] == "alias" and info[1] not in commands:
            continue
        cmd_lines.append(f"{cname}: PFN_{cname};")
    cmd_lines.append("")

    # Helpers to load commands without polymorphic bloat.
    cmd_lines.extend([
        "loadInstanceProc :: (dst: **void, instance: VkInstance, name: string) {",
        "    raw := vkGetInstanceProcAddr(instance, name.Data);",
        "    dst.* = (cast(**void) *raw).*;",
        "}",
        "",
        "loadDeviceProc :: (dst: **void, device: VkDevice, name: string) {",
        "    raw := vkGetDeviceProcAddr(device, name.Data);",
        "    if raw != null  dst.* = (cast(**void) *raw).*;",
        "}",
        "",
        "loadGlobalProcs :: (getInstanceProcAddr: PFN_vkGetInstanceProcAddr) {",
        "    vkGetInstanceProcAddr = getInstanceProcAddr;",
        "    if vkGetInstanceProcAddr == null  return;",
    ])
    for cname in global_cmds:
        if cname == "vkGetInstanceProcAddr":
            continue
        cmd_lines.append(f'    loadInstanceProc(cast(**void) *{cname}, null, "{cname}\\0");')
    cmd_lines.append("}")
    cmd_lines.append("")

    cmd_lines.extend([
        "loadInstanceProcs :: (instance: VkInstance) {",
        "    if vkGetInstanceProcAddr == null || instance == null  return;",
    ])
    for cname in instance_cmds:
        cmd_lines.append(f'    loadInstanceProc(cast(**void) *{cname}, instance, "{cname}\\0");')
    for cname in device_cmds:
        cmd_lines.append(f'    loadInstanceProc(cast(**void) *{cname}, instance, "{cname}\\0");')
    cmd_lines.append("}")
    cmd_lines.append("")

    cmd_lines.extend([
        "loadDeviceProcs :: (device: VkDevice) {",
        "    if vkGetDeviceProcAddr == null || device == null  return;",
    ])
    for cname in device_cmds:
        cmd_lines.append(f'    loadDeviceProc(cast(**void) *{cname}, device, "{cname}\\0");')
    cmd_lines.append("}")
    cmd_lines.append("")

    with open(os.path.join(out_dir, "commands.sm"), "w", encoding="utf-8", newline="\n") as f:
        f.write("\n".join(cmd_lines))

    print(
        f"Generated Vulkan 1.4.{header_version} bindings in {out_dir}:\n"
        f"  constants: {len(api_constants) + len(ext_constants)}\n"
        f"  handles:   {len(handles)}\n"
        f"  enums:     {len(enum_blocks)} (+ {len(bitmask_types)} bitmasks)\n"
        f"  video:     {len(vid_enums)} enums, {len(vid_structs)} structs\n"
        f"  structs:   {len(structs)} (+ {len(funcpointers)} funcpointers)\n"
        f"  commands:  {len(global_cmds)} global, {len(instance_cmds)} instance, {len(device_cmds)} device"
    )


def main():
    sdk = os.environ.get("VULKAN_SDK", r"C:\VulkanSDK\1.4.350.0")
    default_vk = os.path.join(sdk, "share", "vulkan", "registry", "vk.xml")
    default_video = os.path.join(sdk, "share", "vulkan", "registry", "video.xml")

    parser = argparse.ArgumentParser(description="Generate Seam Vulkan bindings from vk.xml and video.xml.")
    parser.add_argument("--vk-xml", default=default_vk, help="Path to Khronos vk.xml")
    parser.add_argument("--video-xml", default=default_video, help="Path to Khronos video.xml")
    parser.add_argument("--out", default=os.path.join("modules", "Vulkan"), help="Output directory")
    args = parser.parse_args()

    if not os.path.exists(args.vk_xml):
        print(f"error: vk.xml not found at {args.vk_xml}", file=sys.stderr)
        sys.exit(1)
    if not os.path.exists(args.video_xml):
        print(f"error: video.xml not found at {args.video_xml}", file=sys.stderr)
        sys.exit(1)

    generate_vulkan(args.vk_xml, args.video_xml, args.out)


if __name__ == "__main__":
    main()
