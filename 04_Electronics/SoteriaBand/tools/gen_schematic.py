#!/usr/bin/env python3
"""Generate SoteriaBand.kicad_sch — Soteria Band PCB rev A schematic.

Every symbol is embedded in the file (lib_symbols), so the schematic opens with
zero external library dependencies. Connectivity is made with global labels on
short pin stubs; the authoritative net map is the `nets=` dict of each place()
call. Run:

    python3 gen_schematic.py                 # writes ../SoteriaBand.kicad_sch
    python3 gen_schematic.py --check FILE    # compare a kicad-cli netlist export
                                             # against the intended connectivity
"""
import sys
import uuid

OUT = "../SoteriaBand.kicad_sch"
PROJECT = "SoteriaBand"
ROOT_UUID = "e5a7b1c0-0000-4000-8000-1234567890ab"
STUB = 2.54          # wire stub from pin to global label
FONT = "(effects (font (size 1.27 1.27)))"


def u():
    return str(uuid.uuid4())


def fmt(v):
    s = f"{v:.4f}".rstrip("0").rstrip(".")
    return "0" if s in ("-0", "") else s


# ---------------------------------------------------------------- symbol defs
class Pin:
    def __init__(self, num, name, x, y, rot, length=3.81, etype="passive"):
        self.num, self.name = str(num), name
        self.x, self.y, self.rot, self.length, self.etype = x, y, rot, length, etype


class SymDef:
    def __init__(self, name, value, pins, graphics, footprint="", datasheet="",
                 ref_prefix="U", desc=""):
        self.name, self.value, self.pins, self.graphics = name, value, pins, graphics
        self.footprint, self.datasheet = footprint, datasheet
        self.ref_prefix, self.desc = ref_prefix, desc

    def lib_sexpr(self):
        g = "\n".join("      " + x for x in self.graphics)
        p = "\n".join(
            f'      (pin {pin.etype} line (at {fmt(pin.x)} {fmt(pin.y)} {pin.rot}) '
            f'(length {fmt(pin.length)})\n'
            f'        (name "{pin.name}" {FONT})\n'
            f'        (number "{pin.num}" {FONT})\n'
            f"      )"
            for pin in self.pins
        )
        return f'''    (symbol "{PROJECT}:{self.name}"
      (pin_names (offset 1.016))
      (exclude_from_sim no) (in_bom yes) (on_board yes)
      (property "Reference" "{self.ref_prefix}" (at 0 2.54 0) {FONT})
      (property "Value" "{self.value}" (at 0 -2.54 0) {FONT})
      (property "Footprint" "{self.footprint}" (at 0 0 0) (effects (font (size 1.27 1.27)) (hide yes)))
      (property "Datasheet" "{self.datasheet}" (at 0 0 0) (effects (font (size 1.27 1.27)) (hide yes)))
      (property "Description" "{self.desc}" (at 0 0 0) (effects (font (size 1.27 1.27)) (hide yes)))
      (symbol "{self.name}_0_1"
{g}
      )
      (symbol "{self.name}_1_1"
{p}
      )
    )'''


def rect(x1, y1, x2, y2):
    return (f"(rectangle (start {fmt(x1)} {fmt(y1)}) (end {fmt(x2)} {fmt(y2)}) "
            f"(stroke (width 0.254) (type default)) (fill (type background)))")


def line(pts, w=0.254):
    p = " ".join(f"(xy {fmt(x)} {fmt(y)})" for x, y in pts)
    return (f"(polyline (pts {p}) (stroke (width {w}) (type default)) "
            f"(fill (type none)))")


def circle(x, y, r):
    return (f"(circle (center {fmt(x)} {fmt(y)}) (radius {fmt(r)}) "
            f"(stroke (width 0.254) (type default)) (fill (type none)))")


def gtext(s, x, y):
    return f'(text "{s}" (at {fmt(x)} {fmt(y)} 0) {FONT})'


def box_sym(name, value, left, right, width=25.4, plen=3.81, **kw):
    """Rectangular IC symbol. left/right: [(num, name)] or None for a spacer."""
    rows = max(len(left), len(right))
    ytop = (rows - 1) * 2.54 / 2
    hw = width / 2
    pins = []
    for i, e in enumerate(left):
        if e:
            pins.append(Pin(e[0], e[1], -hw - plen, ytop - i * 2.54, 0, plen))
    for i, e in enumerate(right):
        if e:
            pins.append(Pin(e[0], e[1], hw + plen, ytop - i * 2.54, 180, plen))
    g = [rect(-hw, ytop + 2.54, hw, -ytop - 2.54)]
    return SymDef(name, value, pins, g, **kw)


def two_pin_vert(name, value, graphics, ref_prefix, plen=3.302, top_y=3.81, **kw):
    pins = [Pin("1", "1", 0, top_y, 270, plen), Pin("2", "2", 0, -top_y, 90, plen)]
    return SymDef(name, value, pins, graphics, ref_prefix=ref_prefix, **kw)


# generic passives ------------------------------------------------------------
R_GRAPHICS = [rect(-1.016, 2.286, 1.016, -2.286)]
C_GRAPHICS = [line([(-1.524, 0.508), (1.524, 0.508)]),
              line([(-1.524, -0.508), (1.524, -0.508)])]
CP_GRAPHICS = C_GRAPHICS + [gtext("+", 2.286, 1.524)]
L_GRAPHICS = [rect(-1.016, 2.286, 1.016, -2.286), gtext("L", 2.286, 0)]
BAT_GRAPHICS = [line([(-2.032, 0.762), (2.032, 0.762)]),
                line([(-1.016, -0.762), (1.016, -0.762)], w=0.508),
                gtext("+", 2.794, 2.286)]
NTC_GRAPHICS = [rect(-1.016, 2.286, 1.016, -2.286),
                line([(-2.032, -2.54), (2.032, 2.54)]), gtext("t", 2.794, -1.778)]
PIEZO_GRAPHICS = [rect(-3.048, 2.286, 3.048, -2.286), gtext("PIEZO", 0, 0)]
SOLAR_GRAPHICS = [rect(-3.048, 2.286, 3.048, -2.286), gtext("PV", 0, 0),
                  gtext("+", 3.556, 2.286)]

SYM_R = two_pin_vert("R", "R", R_GRAPHICS, "R",
                     footprint="Resistor_SMD:R_0402_1005Metric")
SYM_C = two_pin_vert("C", "C", C_GRAPHICS, "C",
                     footprint="Capacitor_SMD:C_0402_1005Metric")
SYM_C0805 = two_pin_vert("C_0805", "C", C_GRAPHICS, "C",
                         footprint="Capacitor_SMD:C_0805_2012Metric")
SYM_L = two_pin_vert("L", "L", L_GRAPHICS, "L",
                     footprint="Inductor_SMD:L_1210_3225Metric")
SYM_BAT = two_pin_vert("Battery", "LIR3048", BAT_GRAPHICS, "BT",
                       desc="LIR3048 tabbed Li-ion cell, ~300 mAh")
SYM_NTC = two_pin_vert("NTC", "NTC 10k", NTC_GRAPHICS, "RT",
                       footprint="Resistor_SMD:R_0402_1005Metric",
                       desc="10 k NTC at battery tab (BQ21040 TS)")
SYM_PIEZO = two_pin_vert("Piezo", "PKLCS1212E4001-R1", PIEZO_GRAPHICS, "BZ",
                         desc="SMD piezo transducer ~4 kHz")
SYM_SOLAR = two_pin_vert("SolarCell", "PV ~2V", SOLAR_GRAPHICS, "SC",
                         desc="Round epoxy solar cell, off-board, 2 wire pads")

SYM_NFET = SymDef(
    "NFET_GSD", "2N7002",
    [Pin("1", "G", -7.62, 0, 0),
     Pin("2", "S", 0, -7.62, 90),
     Pin("3", "D", 0, 7.62, 270)],
    [rect(-3.81, 3.81, 3.81, -3.81), gtext("NFET", 0, 0)],
    footprint="Package_TO_SOT_SMD:SOT-23",
    desc="N-FET low-side piezo driver (SOT-23: 1=G 2=S 3=D)")

SYM_TP = SymDef("TestPad", "TP",
                [Pin("1", "1", -3.81, 0, 0, 3.048)],
                [circle(0, 0, 0.762)],
                ref_prefix="TP", footprint="TestPoint:TestPoint_Pad_1.5x1.5mm",
                desc="bring-up test pad")

# ------------------------------------------------------------------ placement
LIB = {}          # name -> SymDef
SYMBOLS = []      # instance s-exprs
WIRES = []
LABELS = []
NOCONN = []
TEXTS = []
REFS = set()
NETMAP = {}       # net -> set((ref, pin))


def register(sym):
    LIB[sym.name] = sym
    return sym


for s in (SYM_R, SYM_C, SYM_C0805, SYM_L, SYM_BAT, SYM_NTC, SYM_PIEZO,
          SYM_SOLAR, SYM_NFET, SYM_TP):
    register(s)


def glabel(net, x, y, rot):
    just = "left" if rot in (0, 90) else "right"
    LABELS.append(
        f'  (global_label "{net}" (shape passive) (at {fmt(x)} {fmt(y)} {rot})\n'
        f'    (effects (font (size 1.27 1.27)) (justify {just}))\n'
        f'    (uuid "{u()}")\n'
        f"  )")


def wire(x1, y1, x2, y2):
    WIRES.append(
        f"  (wire (pts (xy {fmt(x1)} {fmt(y1)}) (xy {fmt(x2)} {fmt(y2)}))\n"
        f'    (stroke (width 0) (type default)) (uuid "{u()}")\n'
        f"  )")


def noconnect(x, y):
    NOCONN.append(f'  (no_connect (at {fmt(x)} {fmt(y)}) (uuid "{u()}"))')


def note(s, x, y, size=2.0):
    body = s.replace('"', "'")
    TEXTS.append(
        f'  (text "{body}" (exclude_from_sim no) (at {fmt(x)} {fmt(y)} 0)\n'
        f"    (effects (font (size {size} {size})) (justify left))\n"
        f'    (uuid "{u()}")\n'
        f"  )")


def place(sym, ref, x, y, nets, value=None, dnp=False):
    """Place symbol at (x,y) rot 0; nets maps EVERY pin number -> net | 'NC'."""
    assert abs(x / 1.27 - round(x / 1.27)) < 1e-6, f"{ref}: x={x} off 1.27 grid"
    assert abs(y / 1.27 - round(y / 1.27)) < 1e-6, f"{ref}: y={y} off 1.27 grid"
    assert ref not in REFS, f"duplicate ref {ref}"
    REFS.add(ref)
    given, actual = set(nets), {p.num for p in sym.pins}
    assert given == actual, f"{ref}: pins {sorted(actual)} vs nets {sorted(given)}"
    val = value or sym.value
    ytop = max(p.y for p in sym.pins) if sym.pins else 0
    ybot = min(p.y for p in sym.pins) if sym.pins else 0
    pin_uuids = "\n".join(f'    (pin "{p.num}" (uuid "{u()}"))' for p in sym.pins)
    SYMBOLS.append(f'''  (symbol
    (lib_id "{PROJECT}:{sym.name}")
    (at {fmt(x)} {fmt(y)} 0)
    (unit 1)
    (exclude_from_sim no) (in_bom yes) (on_board yes) (dnp {"yes" if dnp else "no"})
    (uuid "{u()}")
    (property "Reference" "{ref}" (at {fmt(x)} {fmt(y - ytop - 5.08)} 0) {FONT})
    (property "Value" "{val}" (at {fmt(x)} {fmt(y - ybot + 5.08)} 0) {FONT})
    (property "Footprint" "{sym.footprint}" (at {fmt(x)} {fmt(y)} 0) (effects (font (size 1.27 1.27)) (hide yes)))
    (property "Datasheet" "{sym.datasheet}" (at {fmt(x)} {fmt(y)} 0) (effects (font (size 1.27 1.27)) (hide yes)))
{pin_uuids}
    (instances (project "{PROJECT}" (path "/{ROOT_UUID}" (reference "{ref}") (unit 1))))
  )''')
    for p in sym.pins:
        ax, ay = x + p.x, y - p.y          # schematic Y grows downward
        netname = nets[p.num]
        if netname == "NC":
            noconnect(ax, ay)
            continue
        dx, dy = {0: (-STUB, 0), 180: (STUB, 0), 270: (0, -STUB), 90: (0, STUB)}[p.rot]
        lx, ly = ax + dx, ay + dy
        wire(ax, ay, lx, ly)
        rot = {0: 180, 180: 0, 270: 90, 90: 270}[p.rot]
        glabel(netname, lx, ly, rot)
        NETMAP.setdefault(netname, set()).add((ref, p.num))


# ============================ COMPONENT DEFINITIONS (filled from datasheets) =
G = 2.54

SYM_PFET = register(SymDef(
    "PFET_GSD", "SI2301CDS",
    [Pin("1", "G", -7.62, 0, 0),
     Pin("2", "S", 0, 7.62, 270),
     Pin("3", "D", 0, -7.62, 90)],
    [rect(-3.81, 3.81, 3.81, -3.81), gtext("PFET", 0, 0)],
    footprint="Package_TO_SOT_SMD:SOT-23",
    desc="P-FET high-side load switch (SOT-23: 1=G 2=S 3=D)"))

XTAL_GRAPHICS = [rect(-1.016, 1.524, 1.016, -1.524),
                 line([(-1.778, 2.032), (-1.778, -2.032)]),
                 line([(1.778, 2.032), (1.778, -2.032)])]
SYM_XTAL = register(two_pin_vert(
    "Crystal_32k", "32.768kHz 12.5pF", XTAL_GRAPHICS, "X",
    footprint="Crystal:Crystal_SMD_3215-2Pin_3.2x1.5mm",
    desc="LFCLK crystal on module XL1/XL2"))


def build():
    # ---------------------------------------------------------------- U1 module
    mdbt = register(box_sym(
        "MDBT50Q-1MV2", "MDBT50Q-1MV2",
        left=[("30", "VDDH"), ("28", "VDD"), ("31", "DCCH"), None,
              ("32", "VBUS"), ("35", "D+"), ("34", "D-"), None,
              ("51", "SWDIO"), ("53", "SWDCLK"), ("40", "P0.18/nRESET"), None,
              ("17", "P0.00/XL1"), ("18", "P0.01/XL2"), None,
              ("1", "GND"), ("2", "GND"), ("15", "GND"), ("33", "GND"),
              ("55", "GND")],
        right=[("48", "P0.24"), ("46", "P0.22"), ("44", "P0.20"),
               ("37", "P0.13"), ("38", "P0.16"), ("41", "P0.17"),
               ("22", "P0.06"), ("24", "P0.08"), None,
               ("3", "P1.10"), ("4", "P1.11"), ("5", "P1.12"), ("6", "P1.13"),
               ("7", "P1.14"), ("8", "P1.15"), ("9", "P0.03"), ("10", "P0.29"),
               ("11", "P0.02"), ("12", "P0.31"), ("13", "P0.28"),
               ("14", "P0.30"), ("16", "P0.27"), ("19", "P0.26"),
               ("20", "P0.04"), ("21", "P0.05"), ("23", "P0.07"),
               ("25", "P1.08"), ("26", "P1.09"), ("27", "P0.11"),
               ("29", "P0.12"), ("36", "P0.14"), ("39", "P0.15"),
               ("42", "P0.19"), ("43", "P0.21"), ("45", "P0.23"),
               ("47", "P1.00"), ("49", "P0.25"), ("50", "P1.02"),
               ("52", "P0.09/NFC1"), ("54", "P0.10/NFC2"), ("56", "P1.04"),
               ("57", "P1.06"), ("58", "P1.07"), ("59", "P1.05"),
               ("60", "P1.03"), ("61", "P1.01")],
        width=33.02,
        datasheet="https://www.raytac.com/download/index.php?index_id=43",
        desc="nRF52840 module, chip antenna, FCC/CE pre-certified. "
             "Antenna end AT board edge, keep-out per Raytac guide."))
    place(mdbt, "U1", 30 * G, 110 * G, {
        "30": "VSYS", "28": "3V3", "31": "DCCH", "32": "VBUS_5V",
        "35": "USB_DP_M", "34": "USB_DM_M", "51": "SWDIO", "53": "SWDCLK",
        "40": "nRESET", "17": "XL1", "18": "XL2",
        "1": "GND", "2": "GND", "15": "GND", "33": "GND", "55": "GND",
        "48": "SDA", "46": "SCL", "44": "HR_INT", "37": "BUZZ",
        "38": "GAUGE_ALRT", "41": "CHG_STAT", "22": "TP1", "24": "TP2",
        **{n: "NC" for n in ("3 4 5 6 7 8 9 10 11 12 13 14 16 19 20 21 23 25 "
                             "26 27 29 36 39 42 43 45 47 49 50 52 54 56 57 58 "
                             "59 60 61").split()}})
    # module support parts: REG0 DC/DC inductor, LFCLK crystal, decoupling
    place(SYM_L, "L3", 50 * G, 127 * G, {"1": "DCCH", "2": "3V3"},
          value="10uH 0603 >80mA")
    place(SYM_XTAL, "X1", 50 * G, 135 * G, {"1": "XL1", "2": "XL2"})
    place(SYM_C, "C13", 54 * G, 135 * G, {"1": "XL1", "2": "GND"}, value="12pF")
    place(SYM_C, "C14", 58 * G, 135 * G, {"1": "XL2", "2": "GND"}, value="12pF")
    place(SYM_C, "C15", 16 * G, 150 * G, {"1": "VSYS", "2": "GND"}, value="10uF")
    place(SYM_C, "C16", 20 * G, 150 * G, {"1": "VSYS", "2": "GND"}, value="100nF")
    place(SYM_C, "C17", 24 * G, 150 * G, {"1": "3V3", "2": "GND"}, value="10uF")
    place(SYM_C, "C18", 28 * G, 150 * G, {"1": "3V3", "2": "GND"}, value="100nF")
    place(SYM_C, "C1", 32 * G, 150 * G, {"1": "VBUS_5V", "2": "GND"},
          value="10uF")
    # I2C bus + interrupt pull-ups (3V3 = REG0 output; REGOUT0 must be 3.3 V)
    place(SYM_R, "R6", 38 * G, 150 * G, {"1": "3V3", "2": "SDA"}, value="4.7k")
    place(SYM_R, "R7", 42 * G, 150 * G, {"1": "3V3", "2": "SCL"}, value="4.7k")
    place(SYM_R, "R20", 46 * G, 150 * G, {"1": "3V3", "2": "HR_INT"},
          value="10k")
    place(SYM_TP, "TP1", 66 * G, 135 * G, {"1": "TP1"})
    place(SYM_TP, "TP2", 66 * G, 139 * G, {"1": "TP2"})

    # --------------------------------------------------------------- J1 USB-C
    usbc = register(box_sym(
        "USB_C_16pin", "TYPE-C-31-M-12",
        left=[],
        right=[("A4", "VBUS"), ("B4", "VBUS"), ("A9", "VBUS"), ("B9", "VBUS"),
               None, ("A5", "CC1"), ("B5", "CC2"), None,
               ("A6", "D+"), ("B6", "D+"), ("A7", "D-"), ("B7", "D-"), None,
               ("A8", "SBU1"), ("B8", "SBU2"), None,
               ("A1", "GND"), ("B1", "GND"), ("A12", "GND"), ("B12", "GND"),
               ("SH", "SHIELD")],
        width=20.32,
        footprint="Connector_USB:USB_C_Receptacle_HRO_TYPE-C-31-M-12",
        desc="USB-C receptacle, USB 2.0, LCSC C165948 basic part"))
    place(usbc, "J1", 20 * G, 28 * G, {
        "A4": "VBUS_5V", "B4": "VBUS_5V", "A9": "VBUS_5V", "B9": "VBUS_5V",
        "A5": "CC1", "B5": "CC2",
        "A6": "USB_DP_C", "B6": "USB_DP_C", "A7": "USB_DM_C", "B7": "USB_DM_C",
        "A8": "NC", "B8": "NC",
        "A1": "GND", "B1": "GND", "A12": "GND", "B12": "GND", "SH": "GND"})
    place(SYM_R, "R1", 32 * G, 44 * G, {"1": "CC1", "2": "GND"}, value="5.1k")
    place(SYM_R, "R2", 36 * G, 44 * G, {"1": "CC2", "2": "GND"}, value="5.1k")
    # U7 ESD array: pins 1<->6 and 3<->4 are internally the same node
    usblc6 = register(box_sym(
        "USBLC6-2SC6", "USBLC6-2SC6",
        left=[("1", "I/O1"), ("3", "I/O2"), ("2", "GND")],
        right=[("6", "I/O1"), ("4", "I/O2"), ("5", "VBUS")],
        width=17.78, footprint="Package_TO_SOT_SMD:SOT-23-6",
        desc="USB 2.0 ESD array, flow-through (SC6 = SOT-23-6, NOT SOT-666)"))
    place(usblc6, "U7", 46 * G, 26 * G, {
        "1": "USB_DM_C", "6": "USB_DM", "3": "USB_DP_C", "4": "USB_DP",
        "2": "GND", "5": "VBUS_5V"})
    # series resistors between ESD array and module (Raytac reference circuit)
    place(SYM_R, "R18", 57 * G, 26 * G, {"1": "USB_DP", "2": "USB_DP_M"},
          value="27R")
    place(SYM_R, "R19", 61 * G, 26 * G, {"1": "USB_DM", "2": "USB_DM_M"},
          value="27R")

    # --------------------------------------------------------- U4 BQ21040 charger
    bq21040 = register(box_sym(
        "BQ21040", "BQ21040DBVR",
        left=[("6", "VIN"), ("5", "GND"), ("4", "ISET"), ("1", "TS")],
        right=[("2", "OUT"), ("3", "~{CHG}")],
        width=17.78, footprint="Package_TO_SOT_SMD:SOT-23-6",
        datasheet="https://www.ti.com/lit/ds/symlink/bq21040.pdf",
        desc="Li-ion linear charger 4.2 V, ISET 9.09k = ~60 mA, NTC-guarded"))
    place(bq21040, "U4", 80 * G, 30 * G, {
        "6": "VBUS_5V", "5": "GND", "4": "ISET", "1": "TS",
        "2": "BAT+", "3": "CHG_STAT"})
    place(SYM_C, "C2", 70 * G, 44 * G, {"1": "VBUS_5V", "2": "GND"},
          value="1uF")
    place(SYM_R, "R3", 74 * G, 44 * G, {"1": "ISET", "2": "GND"},
          value="9.09k")
    place(SYM_NTC, "RT1", 78 * G, 44 * G, {"1": "TS", "2": "GND"},
          value="10k NTC B3370 (103AT-2)")
    place(SYM_C, "C3", 90 * G, 44 * G, {"1": "BAT+", "2": "GND"}, value="1uF")
    place(SYM_R, "R4", 95 * G, 44 * G, {"1": "3V3", "2": "CHG_STAT"},
          value="100k")

    # ------------------------------------------------------- battery + fuel gauge
    place(SYM_BAT, "BT1", 20 * G, 60 * G, {"1": "BAT+", "2": "GND"},
          value="LIR3048 ~300mAh")
    max17048 = register(box_sym(
        "MAX17048", "MAX17048G+T10",
        left=[("3", "VDD"), ("1", "CTG"), ("6", "QSTRT"), ("4", "GND"),
              ("EP", "EP")],
        right=[("8", "SDA"), ("7", "SCL"), ("5", "~{ALRT}"), ("2", "CELL")],
        width=17.78,
        footprint="Package_SON:WSON-8-1EP_2x2mm_P0.5mm_EP0.9x1.6mm",
        datasheet="https://www.analog.com/media/en/technical-documentation/data-sheets/max17048-max17049.pdf",
        desc="Fuel gauge on BAT+ (senses via VDD); I2C addr 0x36"))
    place(max17048, "U5", 40 * G, 60 * G, {
        "3": "BAT+", "1": "GND", "6": "GND", "4": "GND", "EP": "GND",
        "8": "SDA", "7": "SCL", "5": "GAUGE_ALRT", "2": "NC"})
    place(SYM_C, "C4", 50 * G, 72 * G, {"1": "BAT+", "2": "GND"},
          value="100nF")
    place(SYM_R, "R5", 54 * G, 60 * G, {"1": "3V3", "2": "GAUGE_ALRT"},
          value="100k")

    # -------------------------------------------------- U3 BQ25570 solar harvester
    place(SYM_SOLAR, "SC1", 113 * G, 24 * G, {"1": "SOLAR_IN", "2": "GND"})
    place(SYM_C, "C5", 119 * G, 24 * G, {"1": "SOLAR_IN", "2": "GND"},
          value="4.7uF")
    place(SYM_C, "C6", 123 * G, 24 * G, {"1": "SOLAR_IN", "2": "GND"},
          value="100nF")
    place(SYM_L, "L1", 128 * G, 24 * G, {"1": "SOLAR_IN", "2": "LBOOST_SW"},
          value="22uH LPS3015 >285mA")
    bq25570 = register(box_sym(
        "BQ25570", "BQ25570RGR",
        left=[("2", "VIN_DC"), ("20", "LBOOST"), None,
              ("3", "VOC_SAMP"), ("4", "VREF_SAMP"), None,
              ("5", "~{EN}"), ("6", "VOUT_EN"), ("12", "VOUT_SET"), None,
              ("1", "VSS1"), ("15", "VSS2")],
        right=[("19", "VSTOR"), ("18", "VBAT"), ("13", "VBAT_OK"), None,
               ("8", "VRDIV"), ("7", "VBAT_OV"), ("10", "OK_HYST"),
               ("11", "OK_PROG"), None,
               ("14", "VOUT"), ("16", "LBUCK"), None,
               ("9", "NC1"), ("17", "NC2"), ("EP", "PAD")],
        width=22.86,
        footprint="Package_DFN_QFN:QFN-20-1EP_3.5x3.5mm_P0.5mm_EP2x2mm",
        datasheet="https://www.ti.com/lit/ds/symlink/bq25570.pdf",
        desc="Energy-harvesting boost charger; buck section unpopulated; "
             "MPPT 80% strap; keep L1/CIN/CSTOR tight to IC"))
    place(bq25570, "U3", 153 * G, 32 * G, {
        "2": "SOLAR_IN", "20": "LBOOST_SW",
        "3": "VOC_SAMP", "4": "VREF_SAMP",
        "5": "GND", "6": "GND", "12": "GND",     # EN low=on; buck off
        "1": "GND", "15": "GND",
        "19": "VSTOR", "18": "BAT+", "13": "BQ_OK",
        "8": "VRDIV", "7": "BQ_OV", "10": "BQ_OKH", "11": "BQ_OKP",
        "14": "NC", "16": "NC",                  # unused buck: float
        "9": "GND", "17": "GND", "EP": "GND"})
    place(SYM_C, "C7", 145 * G, 50 * G, {"1": "VREF_SAMP", "2": "GND"},
          value="10nF C0G low-leak")
    place(SYM_C, "C8", 149 * G, 50 * G, {"1": "VSTOR", "2": "GND"},
          value="4.7uF")
    place(SYM_C, "C9", 153 * G, 50 * G, {"1": "VSTOR", "2": "GND"},
          value="100nF")
    # VBAT_OV divider: 4.18 V (ROV2 top VRDIV->tap, ROV1 tap->GND)
    place(SYM_R, "R9", 172 * G, 22 * G, {"1": "VRDIV", "2": "BQ_OV"},
          value="7.32M 1%")
    place(SYM_R, "R10", 172 * G, 30 * G, {"1": "BQ_OV", "2": "GND"},
          value="5.62M 1%")
    # VBAT_OK string: 3.03 V falling / 3.23 V rising
    place(SYM_R, "R11", 178 * G, 22 * G, {"1": "VRDIV", "2": "BQ_OKH"},
          value="806k 1%")
    place(SYM_R, "R12", 178 * G, 30 * G, {"1": "BQ_OKH", "2": "BQ_OKP"},
          value="7.32M 1%")
    place(SYM_R, "R13", 178 * G, 38 * G, {"1": "BQ_OKP", "2": "GND"},
          value="4.87M 1%")
    # MPPT: 80% strap (0R to VSTOR); DNP divider for custom ratio (sum ~20M)
    place(SYM_R, "R14", 184 * G, 22 * G, {"1": "VSTOR", "2": "VOC_SAMP"},
          value="0R")
    place(SYM_R, "R15", 190 * G, 22 * G, {"1": "SOLAR_IN", "2": "VOC_SAMP"},
          value="DNP", dnp=True)
    place(SYM_R, "R16", 190 * G, 30 * G, {"1": "VOC_SAMP", "2": "GND"},
          value="DNP", dnp=True)

    # ------------------------------------- VBAT_OK-gated load switch VSTOR->VSYS
    place(SYM_PFET, "Q2", 205 * G, 26 * G, {"1": "PFET_G", "2": "VSTOR",
                                            "3": "VSYS"})
    place(SYM_R, "R17", 205 * G, 16 * G, {"1": "VSTOR", "2": "PFET_G"},
          value="10M")
    # R21+C21 soft-start: gate falls ~10 ms -> VSYS bulk inrush stays tens of mA
    place(SYM_R, "R21", 209 * G, 40 * G, {"1": "PFET_G", "2": "PFET_DRV"},
          value="1M")
    place(SYM_C, "C21", 210 * G, 16 * G, {"1": "VSTOR", "2": "PFET_G"},
          value="10nF")
    place(SYM_NFET, "Q3", 205 * G, 40 * G, {"1": "BQ_OK", "2": "GND",
                                            "3": "PFET_DRV"})
    place(SYM_TP, "TP3", 205 * G, 50 * G, {"1": "BQ_OK"})
    place(SYM_C0805, "C10", 214 * G, 16 * G, {"1": "VSYS", "2": "GND"},
          value="100uF")
    place(SYM_C0805, "C11", 218 * G, 16 * G, {"1": "VSYS", "2": "GND"},
          value="100uF")
    place(SYM_C, "C12", 222 * G, 16 * G, {"1": "VSYS", "2": "GND"},
          value="100nF")

    # ----------------------------------------------------------- U6 TPS7A02 1V8
    tps7a02 = register(box_sym(
        "TPS7A02", "TPS7A0218PDBVR",
        left=[("1", "IN"), ("3", "EN"), ("2", "GND")],
        right=[("5", "OUT"), ("4", "NC")],
        width=15.24, footprint="Package_TO_SOT_SMD:SOT-23-5",
        datasheet="https://www.ti.com/lit/ds/symlink/tps7a02.pdf",
        desc="1.8 V 25 nA-Iq LDO for MAX30102 VDD"))
    place(tps7a02, "U6", 88 * G, 96 * G, {
        "1": "VSYS", "3": "VSYS", "2": "GND", "5": "1V8", "4": "NC"})
    place(SYM_C, "C19", 80 * G, 106 * G, {"1": "VSYS", "2": "GND"},
          value="1uF")
    place(SYM_C, "C20", 96 * G, 106 * G, {"1": "1V8", "2": "GND"},
          value="1uF")

    # --------------------------------------------------------- U2 MAX30102 sensor
    max30102 = register(box_sym(
        "MAX30102", "MAX30102EFD+",
        left=[("11", "VDD"), ("9", "VLED+"), ("10", "VLED+"), None,
              ("12", "GND"), ("4", "PGND")],
        right=[("2", "SCL"), ("3", "SDA"), ("13", "~{INT}"), None,
               ("1", "NC"), ("5", "NC"), ("6", "NC"), ("7", "NC"),
               ("8", "NC"), ("14", "NC")],
        width=20.32,
        footprint="OptoDevice:Maxim_OLGA-14_3.3x5.6mm_P0.8mm",
        datasheet="https://www.analog.com/media/en/technical-documentation/data-sheets/max30102.pdf",
        desc="HR/SpO2 sensor. NC pads: solder for mechanics, keep floating. "
             "VDD bypass to GND, VLED+ bypass to PGND, both tight to IC. "
             "I2C 0x57. Bottom (skin) side, optical window."))
    place(max30102, "U2", 120 * G, 96 * G, {
        "11": "1V8", "9": "VSYS", "10": "VSYS", "12": "GND", "4": "GND",
        "2": "SCL", "3": "SDA", "13": "HR_INT",
        "1": "NC", "5": "NC", "6": "NC", "7": "NC", "8": "NC", "14": "NC"})
    place(SYM_C, "C22", 112 * G, 108 * G, {"1": "1V8", "2": "GND"},
          value="100nF")
    place(SYM_C, "C23", 116 * G, 108 * G, {"1": "1V8", "2": "GND"},
          value="10uF")
    place(SYM_C, "C24", 124 * G, 108 * G, {"1": "VSYS", "2": "GND"},
          value="100nF")
    place(SYM_C, "C25", 128 * G, 108 * G, {"1": "VSYS", "2": "GND"},
          value="10uF")

    # ------------------------------------------------------------ J2 TC2030 SWD
    tc2030 = register(box_sym(
        "TC2030_SWD", "TC2030-IDC-NL",
        left=[("1", "VTref"), ("2", "SWDIO"), ("3", "nRESET"),
              ("4", "SWCLK"), ("5", "GND"), ("6", "SWO")],
        right=[],
        width=17.78,
        footprint="Connector:Tag-Connect_TC2030-IDC-NL_2x03_P1.27mm_Vertical",
        datasheet="https://www.tag-connect.com/wp-content/uploads/bsk-pdf-manager/TC2030-CTX_1.pdf",
        desc="Pogo-pad SWD, bottom side; one-time bootloader flash"))
    place(tc2030, "J2", 80 * G, 128 * G, {
        "1": "3V3", "2": "SWDIO", "3": "nRESET", "4": "SWDCLK", "5": "GND",
        "6": "NC"})

    # --------------------------------------------------------------- buzzer drive
    place(SYM_NFET, "Q1", 154 * G, 110 * G, {"1": "BUZZ", "2": "GND",
                                             "3": "BUZZ_DRN"})
    place(SYM_R, "R8", 147 * G, 117 * G, {"1": "BUZZ", "2": "GND"},
          value="1k")
    place(SYM_PIEZO, "BZ1", 164 * G, 101 * G, {"1": "VSYS", "2": "BUZZ_DRN"})
    place(SYM_L, "L2", 169 * G, 101 * G, {"1": "VSYS", "2": "BUZZ_DRN"},
          value="DNP resonant boost", dnp=True)

    # ------------------------------------------------------------------ sheet notes
    note("SOTERIA BAND rev A — generated schematic. Sections: USB/charger (top left), "
         "solar harvester + load switch (top right),\\nmodule (bottom left), LDO + HR sensor "
         "(bottom middle), buzzer + SWD (bottom right).", 8 * G, 4 * G, 2.5)
    note("POWER: VSTOR = harvester rail. Q2/Q3 load switch (TI-recommended) gates "
         "VSTOR->VSYS at VBAT_OK 3.03V off / 3.23V on\\n— BQ25570's own VBAT_UV is fixed "
         "1.95V and only isolates the battery, NOT the load. Loads on VSYS: nRF VDDH, "
         "TPS7A02, VLED+, piezo.\\nMAX17048 sits on BAT+ directly (3-4uA, accepted).",
         172 * G, 62 * G)
    note("BQ25570: buck UNPOPULATED (VOUT_EN/VOUT_SET to GND, LBUCK/VOUT float). "
         "EN tied low = always on.\\nMPPT = 80% VOC strap R14 0R to VSTOR; R15/R16 DNP "
         "divider (sum ~20M) if cells measure off 80%.\\nVBAT_OV = 4.18V (5.62M/7.32M). "
         "CREF must be C0G low-leakage; no copper pour near dividers.", 140 * G, 70 * G)
    note("nRF: REG0 high-voltage mode - VSYS into VDDH, VDD = REG0 OUTPUT (3V3 net; "
         "set UICR REGOUT0=3.3V - Adafruit bootloader does).\\nL3 10uH DCCH->VDD enables "
         "REG0 DC/DC (harmless in LDO mode). NEVER tie VDD to VDDH. 27R series in USB "
         "D+/D-.\\nX1 32.768kHz: module has NO internal LFCLK crystal; matches Feather "
         "BSP. All P1.x + P0.02/03/09/10/28-31 pins are LF-only (no I2C/PWM).",
         8 * G, 160 * G)
    note("CHARGER: BQ21040DBVR (SOT-23-6; 'DSQR' does not exist). /CHG open-drain -> "
         "CHG_STAT (P0.17), 100k pullup.\\nTS needs 103AT-2 class 10k B3370 NTC at the "
         "cell tab - other betas shift the 0/45C window.", 60 * G, 14 * G)
    note("FIRMWARE PIN MAP (BOARD_SOTERIA_A): SDA=P0.24 SCL=P0.22 HR_INT=P0.20 "
         "BUZZ=P0.13 GAUGE_ALRT=P0.16 CHG_STAT=P0.17\\nTP1=P0.06 TP2=P0.08. I2C: "
         "MAX30102 0x57, MAX17048 0x36. Buzzer replaces all LED code paths (CMD_BLINK "
         "= beep).", 8 * G, 156 * G, 1.6)
    note("LAYOUT: module antenna AT board edge w/ keep-out; MAX30102 bottom side "
         "centered (optical window); BQ25570 L1/CIN/CSTOR tight;\\nTC2030 pads bottom "
         "side; USB-C on chord opposite antenna; 4-layer Sig/GND/PWR/Sig ENIG.",
         100 * G, 160 * G)


# ------------------------------------------------------------------- assembly
def emit():
    libs = "\n".join(s.lib_sexpr() for s in LIB.values())
    body = "\n".join(SYMBOLS + WIRES + LABELS + NOCONN + TEXTS)
    return f'''(kicad_sch
  (version 20250114)
  (generator "eeschema")
  (generator_version "9.0")
  (uuid "{ROOT_UUID}")
  (paper "A2")
  (title_block
    (title "Soteria Band — PCB rev A")
    (date "2026-07-14")
    (rev "A")
    (company "Soteria (bachelor thesis)")
    (comment 1 "Generated from DESIGN.md locked component selection 2026-07-11")
  )
  (lib_symbols
{libs}
  )
{body}
  (sheet_instances
    (path "/" (page "1"))
  )
  (embedded_fonts no)
)
'''


def parse_sexpr(txt):
    import re
    toks = re.findall(r'"(?:[^"\\]|\\.)*"|\(|\)|[^\s()"]+', txt)

    def rd(i):
        out = []
        i += 1
        while toks[i] != ")":
            if toks[i] == "(":
                node, i = rd(i)
                out.append(node)
            else:
                t = toks[i]
                out.append(t[1:-1] if t.startswith('"') else t)
                i += 1
        return out, i + 1

    return rd(0)[0]


def check(netlist_path):
    """Compare a `kicad-cli sch export netlist` s-expr file against NETMAP."""
    tree = parse_sexpr(open(netlist_path).read())
    nets_node = next(n for n in tree if isinstance(n, list) and n[0] == "nets")
    got = {}
    for net in nets_node[1:]:
        name = next(c[1] for c in net if isinstance(c, list) and c[0] == "name")
        name = name.lstrip("/")
        nodes = set()
        for c in net:
            if isinstance(c, list) and c[0] == "node":
                ref = next(x[1] for x in c if isinstance(x, list) and x[0] == "ref")
                pin = next(x[1] for x in c if isinstance(x, list) and x[0] == "pin")
                nodes.add((ref, pin))
        got[name] = got.get(name, set()) | nodes
    ok = True
    for net, pins in sorted(NETMAP.items()):
        if net not in got:
            print(f"MISSING net {net} (expected {sorted(pins)})")
            ok = False
        elif got[net] != pins:
            print(f"MISMATCH {net}:\n  expected {sorted(pins)}\n  got      {sorted(got[net])}")
            ok = False
    extra = {n: p for n, p in got.items()
             if n not in NETMAP and not n.startswith("unconnected-") and len(p) > 1}
    for n, p in sorted(extra.items()):
        print(f"UNEXPECTED multi-pin net {n}: {sorted(p)}")
        ok = False
    print("NETLIST CHECK:", "PASS" if ok else "FAIL")
    return ok


def emit_symlib():
    """Standalone .kicad_sym library of the same parts (browsable in KiCad)."""
    libs = "\n".join(
        s.lib_sexpr().replace(f'(symbol "{PROJECT}:{s.name}"', f'(symbol "{s.name}"', 1)
        for s in LIB.values())
    return ('(kicad_symbol_lib\n  (version 20241209)\n'
            '  (generator "kicad_symbol_editor")\n  (generator_version "9.0")\n'
            f"{libs}\n)\n")


SYM_LIB_TABLE = f'''(sym_lib_table
  (version 7)
  (lib (name "{PROJECT}")(type "KiCad")(uri "${{KIPRJMOD}}/{PROJECT}.kicad_sym")(options "")(descr "Soteria Band rev A parts"))
)
'''

KICAD_PRO = '''{
  "meta": { "filename": "SoteriaBand.kicad_pro", "version": 3 },
  "sheets": [ [ "e5a7b1c0-0000-4000-8000-1234567890ab", "Root" ] ]
}
'''

if __name__ == "__main__":
    build()
    if len(sys.argv) > 2 and sys.argv[1] == "--check":
        sys.exit(0 if check(sys.argv[2]) else 1)
    import os
    here = os.path.dirname(os.path.abspath(__file__))
    out = os.path.join(here, OUT)
    with open(out, "w") as f:
        f.write(emit())
    proj = os.path.dirname(out)
    with open(os.path.join(proj, f"{PROJECT}.kicad_sym"), "w") as f:
        f.write(emit_symlib())
    with open(os.path.join(proj, "sym-lib-table"), "w") as f:
        f.write(SYM_LIB_TABLE)
    pro = os.path.join(proj, f"{PROJECT}.kicad_pro")
    if not os.path.exists(pro):
        with open(pro, "w") as f:
            f.write(KICAD_PRO)
    print(f"wrote {out} — {len(SYMBOLS)} symbols, {len(LABELS)} labels, "
          f"{len(NETMAP)} nets")
