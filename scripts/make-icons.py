#!/usr/bin/env python3
"""Writes the app icon (App/AppIcon.icon) and the menu bar icon (MenuBarIcon in App/Assets.xcassets).

The drawing: a mouse whose right button is pressed (coloured in), with a context menu below that
button. The app icon is an Icon Composer document: one set of layers in the full-colour version
(blue tile, orange button), the dark version (midnight tile, blue button) and a one-colour version
macOS uses for the tinted and clear icon styles, where the pressed button is the brightest shape.

    scripts/make-icons.py

Check every style afterwards with Icon Composer's renderer, for example:

    "$(xcode-select -p)/../Applications/Icon Composer.app/Contents/Executables/ictool" App/AppIcon.icon \
        --export-image --output-file dark.png --platform macOS --rendition Dark --width 512 --height 512 --scale 1

Renditions: Default, Dark, TintedLight, TintedDark, ClearLight, ClearDark.
"""
import json
import os
import shutil

ROOT = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..")
ICON = os.path.join(ROOT, "App", "AppIcon.icon")
MENU_BAR = os.path.join(ROOT, "App", "Assets.xcassets", "MenuBarIcon.imageset")

# The mouse, in the mockup's coordinates (an 824-point tile at 100,100).
BODY = ("M420,226 C536,226 596,300 596,424 L596,616 C596,742 524,806 420,806 "
        "C316,806 244,742 244,616 L244,424 C244,300 304,226 420,226 Z")

# Icon Composer's canvas is the tile itself, 1024 points square; the art sits 30 left and 8 up.
SCALE = 1024 / 824
TO_CANVAS = f"matrix({SCALE:.5f} 0 0 {SCALE:.5f} {-SCALE * 130:.3f} {-SCALE * 108:.3f})"

PALETTES = {
    "Colour": dict(mouse=("#FFFFFF", "#DCE3EC"), seam="#A9B4C4", wheel="#5E6878",
                   pressed=("#FFB340", "#FF8A00"), menu="#FFFFFF", bar="#C9CFD9",
                   chosen="#1F6FEB", chosen_text="#FFFFFF"),
    "Dark": dict(mouse=("#FFFFFF", "#D5DCE6"), seam="#9AA6B8", wheel="#4C5566",
                 pressed=("#4DB0FF", "#0A6CFF"), menu="#F6F8FB", bar="#C6CDD8",
                 chosen="#0A6CFF", chosen_text="#FFFFFF"),
    # Brightness alone tells the parts apart: the pressed button is white, the mouse a mid grey,
    # the menu a light card with its chosen row inverted.
    "Mono": dict(mouse=("#8A8A8A", "#7A7A7A"), seam="#2A2A2A", wheel="#2A2A2A",
                 pressed=("#FFFFFF", "#FFFFFF"), menu="#D0D0D0", bar="#6A6A6A",
                 chosen="#FFFFFF", chosen_text="#3A3A3A"),
}

# Tile colours; macOS shades each into a gradient.
TILE = {"Colour": "0.16078,0.52941,0.96078", "Dark": "0.13333,0.16863,0.23137"}


def gradient(id, top, bottom, diagonal=False):
    end = 'x2="1" y2="1"' if diagonal else 'x2="0" y2="1"'
    return (f'<linearGradient id="{id}" x1="0" y1="0" {end}>'
            f'<stop offset="0" stop-color="{top}"/><stop offset="1" stop-color="{bottom}"/></linearGradient>')


def canvas(inner, defs=""):
    return ('<svg xmlns="http://www.w3.org/2000/svg" width="1024" height="1024" viewBox="0 0 1024 1024">'
            f'<defs>{defs}</defs><g transform="{TO_CANVAS}">{inner}</g></svg>\n')


def layers(p):
    clip = f'<clipPath id="body"><path d="{BODY}"/></clipPath>'
    return {
        "body": canvas(f'<path d="{BODY}" fill="url(#mouse)"/>', gradient("mouse", *p["mouse"], diagonal=True)),
        "pressed": canvas('<g clip-path="url(#body)"><rect x="424" y="200" width="200" height="268" fill="url(#pressed)"/></g>',
                          gradient("pressed", *p["pressed"]) + clip),
        "details": canvas(
            f'<g clip-path="url(#body)">'
            f'<path d="M230,470 Q420,488 610,470" fill="none" stroke="{p["seam"]}" stroke-width="8"/>'
            f'<line x1="420" y1="200" x2="420" y2="476" stroke="{p["seam"]}" stroke-width="8"/></g>'
            f'<rect x="398" y="296" width="44" height="104" rx="22" fill="{p["wheel"]}"/>', clip),
        "menu": canvas(
            f'<g transform="translate(512,488)">'
            f'<rect width="330" height="318" rx="38" fill="{p["menu"]}"/>'
            f'<rect x="38" y="40" width="200" height="30" rx="15" fill="{p["bar"]}"/>'
            f'<rect x="38" y="98" width="240" height="30" rx="15" fill="{p["bar"]}"/>'
            f'<rect x="14" y="148" width="302" height="70" rx="20" fill="{p["chosen"]}"/>'
            f'<rect x="38" y="168" width="180" height="30" rx="15" fill="{p["chosen_text"]}"/>'
            f'<rect x="38" y="238" width="254" height="5" rx="2.5" fill="{p["bar"]}"/>'
            f'<rect x="38" y="262" width="160" height="30" rx="15" fill="{p["bar"]}"/></g>'),
    }


def icon_layer(name, glass):
    # No plain "image-name": Icon Composer uses it in every appearance and ignores the specializations.
    return {
        "glass": glass,
        "image-name-specializations": [
            {"value": f"{name}-Colour.svg"},
            {"appearance": "dark", "value": f"{name}-Dark.svg"},
            {"appearance": "tinted", "value": f"{name}-Mono.svg"},
        ],
        "name": name,
        "position": {"scale": 1, "translation-in-points": [0, 0]},
    }


def write_icon():
    shutil.rmtree(ICON, ignore_errors=True)
    os.makedirs(os.path.join(ICON, "Assets"))
    for key, palette in PALETTES.items():
        for name, svg in layers(palette).items():
            with open(os.path.join(ICON, "Assets", f"{name}-{key}.svg"), "w") as f:
                f.write(svg)
    group = lambda name, members: {
        "layers": members,
        "name": name,
        "shadow": {"kind": "neutral", "opacity": 0.5},
        "translucency": {"enabled": False, "value": 0},
    }
    document = {
        # Likewise no plain "fill", or the dark tile is ignored.
        "fill-specializations": [
            {"value": {"automatic-gradient": f"srgb:{TILE['Colour']},1.00000"}},
            {"appearance": "dark", "value": {"automatic-gradient": f"srgb:{TILE['Dark']},1.00000"}},
        ],
        # Front to back.
        "groups": [
            group("Menu", [icon_layer("menu", True)]),
            group("Mouse", [icon_layer("details", False), icon_layer("pressed", True), icon_layer("body", True)]),
        ],
        "supported-platforms": {"squares": ["macOS"]},
    }
    with open(os.path.join(ICON, "icon.json"), "w") as f:
        json.dump(document, f, indent=2)
        f.write("\n")


def hole(x, y, w, h, r):
    """A rounded rectangle drawn anticlockwise, so it cuts a hole out of a clockwise shape under
    either fill rule (the system's SVG renderer ignores clip-rule)."""
    return (f"M{x + r},{y} A{r},{r} 0 0 0 {x},{y + r} V{y + h - r} "
            f"A{r},{r} 0 0 0 {x + r},{y + h} H{x + w - r} A{r},{r} 0 0 0 {x + w},{y + h - r} "
            f"V{y + r} A{r},{r} 0 0 0 {x + w - r},{y} Z")


def write_menu_bar_icon():
    """One-colour outline drawn as a template image: the outline is the mouse at rest, the filled
    right button is pressed, and the scroll wheel sits on the seam between the buttons."""
    stroke = 36
    # Cut the mouse away around the menu and around the wheel, so both stand clear of it.
    cut = f"M0,0 H1024 V1024 H0 Z {hole(472, 448, 410, 398, 64)} {hole(372, 270, 96, 156, 48)}"
    svg = (
        '<svg xmlns="http://www.w3.org/2000/svg" width="17" height="16" viewBox="196 200 680 640">'
        f'<defs><clipPath id="cut"><path d="{cut}"/></clipPath>'
        f'<clipPath id="body"><path d="{BODY}"/></clipPath></defs>'
        '<g clip-path="url(#cut)">'
        f'<path d="{BODY}" fill="none" stroke="#000" stroke-width="{stroke}"/>'
        '<g clip-path="url(#body)"><rect x="420" y="200" width="220" height="300" fill="#000"/></g>'
        f'<line x1="244" y1="480" x2="430" y2="480" stroke="#000" stroke-width="{stroke}"/>'
        '</g>'
        '<rect x="394" y="292" width="52" height="112" rx="26" fill="#000"/>'
        '<g transform="translate(512,488)">'
        f'<rect x="20" y="20" width="290" height="278" rx="40" fill="none" stroke="#000" stroke-width="{stroke}"/>'
        '<rect x="70" y="76" width="150" height="32" rx="16" fill="#000"/>'
        '<rect x="48" y="140" width="234" height="76" rx="20" fill="#000"/>'
        '<rect x="70" y="240" width="180" height="32" rx="16" fill="#000"/>'
        '</g></svg>\n')
    os.makedirs(MENU_BAR, exist_ok=True)
    with open(os.path.join(MENU_BAR, "MenuBarIcon.svg"), "w") as f:
        f.write(svg)
    contents = {
        "images": [{"filename": "MenuBarIcon.svg", "idiom": "universal"}],
        "info": {"author": "xcode", "version": 1},
        "properties": {"preserves-vector-representation": True, "template-rendering-intent": "template"},
    }
    with open(os.path.join(MENU_BAR, "Contents.json"), "w") as f:
        json.dump(contents, f, indent=2)
        f.write("\n")


if __name__ == "__main__":
    write_icon()
    write_menu_bar_icon()
