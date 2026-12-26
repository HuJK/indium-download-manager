"""The windows of an X display, and where they are: xwininfo -tree is not everywhere."""
from ctypes import CDLL, POINTER, Structure, byref, c_char_p, c_int, c_long, c_short, c_uint, c_ulong, c_ushort, c_void_p

x = CDLL("libX11.so.6")
x.XOpenDisplay.restype = c_void_p
x.XOpenDisplay.argtypes = [c_char_p]
x.XDefaultRootWindow.restype = c_ulong
x.XDefaultRootWindow.argtypes = [c_void_p]
x.XQueryTree.argtypes = [c_void_p, c_ulong, POINTER(c_ulong), POINTER(c_ulong), POINTER(POINTER(c_ulong)), POINTER(c_uint)]


class Attributes(Structure):
    _fields_ = [(n, c_int) for n in ("x", "y", "width", "height", "border", "depth")] + [("visual", c_void_p), ("root", c_ulong)] + [
        (n, c_int) for n in ("c_class", "bit_gravity", "win_gravity", "backing_store")] + [("planes", c_ulong), ("pixel", c_ulong), ("save_under", c_int), ("colormap", c_ulong)] + [
        (n, c_int) for n in ("map_installed", "map_state")] + [(n, c_long) for n in ("all_masks", "your_mask", "no_propagate")] + [("override", c_int), ("screen", c_void_p)]


x.XGetWindowAttributes.argtypes = [c_void_p, c_ulong, POINTER(Attributes)]


class Rectangle(Structure):
    _fields_ = [("x", c_short), ("y", c_short), ("width", c_ushort), ("height", c_ushort)]


ext = CDLL("libXext.so.6")
ext.XShapeGetRectangles.restype = POINTER(Rectangle)
ext.XShapeGetRectangles.argtypes = [c_void_p, c_ulong, c_int, POINTER(c_int), POINTER(c_int)]


def shape(window):
    count, order = c_int(), c_int()
    all = ext.XShapeGetRectangles(display, window, 0, byref(count), byref(order))
    return [f"{r.width}x{r.height}+{r.x}+{r.y}" for r in (all[i] for i in range(count.value))]


def show(window, depth):
    a = Attributes()
    if not x.XGetWindowAttributes(display, window, byref(a)):
        return
    if a.width > 10 and a.height > 10:
        print("  " * depth + f"{window:#x} {a.width}x{a.height}+{a.x}+{a.y} {['unmapped', 'unviewable', 'viewable'][a.map_state]}{' input only' if a.c_class == 2 else ''} depth {a.depth} shape {shape(window)[:6]}")
    root, parent, children, count = c_ulong(), c_ulong(), POINTER(c_ulong)(), c_uint()
    x.XQueryTree(display, window, byref(root), byref(parent), byref(children), byref(count))
    for i in range(count.value):
        show(children[i], depth + 1)


display = x.XOpenDisplay(None)
show(x.XDefaultRootWindow(display), 0)
