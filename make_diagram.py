#!/usr/bin/env python3
"""Generate the README architecture diagram, one SVG per colour scheme.

Two files rather than one self-switching file: GitHub strips <style> blocks
from inline SVG, so a `prefers-color-scheme` media query inside the document
is silently dropped. The README pairs them with <picture>, which GitHub does
honour.

  architecture-{light,dark}.svg — the browser's path: Cloudflare
                                  Access (Cognito sign-in), the one
                                  tunnel the cloudflared connector dialed
                                  out, and per site an internal ALB (its
                                  ACM certificate, checked by
                                  cloudflared) and an NGINX backend.

Run:  python make_diagram.py
"""

import os

HERE = os.path.dirname(os.path.abspath(__file__))

FONT = "-apple-system, BlinkMacSystemFont, Segoe UI, Helvetica, Arial, sans-serif"

THEMES = {
    "dark": {
        "bg": "#0d1117", "panel": "#161b22", "text": "#e6edf3",
        "muted": "#8b949e", "rule": "#30363d",
        "purple": "#c39be8", "green": "#3fb950", "blue": "#58a6ff",
        "amber": "#f2c163", "navy": "#c8d6e8", "pink": "#f778ba",
    },
    "light": {
        "bg": "#ffffff", "panel": "#f6f8fa", "text": "#1f2328",
        "muted": "#59636e", "rule": "#d1d9e0",
        "purple": "#8250df", "green": "#1a7f37", "blue": "#0969da",
        "amber": "#9a6700", "navy": "#475467", "pink": "#bf3989",
    },
}

# Lucide icon paths, on a 24-unit grid.
ICONS = {
    "globe": ['<circle cx="12" cy="12" r="10"/>',
              '<path d="M12 2a14.5 14.5 0 0 0 0 20 14.5 14.5 0 0 0 0-20"/>',
              '<path d="M2 12h20"/>'],
    "user": ['<circle cx="12" cy="8" r="5"/>',
             '<path d="M20 21a8 8 0 0 0-16 0"/>'],
    "signpost": ['<path d="M12 13v8"/>', '<path d="M12 3v3"/>',
                 '<path d="M18 6a2 2 0 0 1 1.387.56l2.307 2.22a1 1 0 0 1 0 '
                 '1.44l-2.307 2.22A2 2 0 0 1 18 13H6a2 2 0 0 1-1.387-.56l-2.306'
                 '-2.22a1 1 0 0 1 0-1.44l2.306-2.22A2 2 0 0 1 6 6z"/>'],
    "server": ['<rect width="20" height="8" x="2" y="2" rx="2" ry="2"/>',
               '<rect width="20" height="8" x="2" y="14" rx="2" ry="2"/>',
               '<line x1="6" x2="6.01" y1="6" y2="6"/>',
               '<line x1="6" x2="6.01" y1="18" y2="18"/>'],
    "badge": ['<path d="M3.85 8.62a4 4 0 0 1 4.78-4.77 4 4 0 0 1 6.74 0 4 4 0 '
              '0 1 4.78 4.78 4 4 0 0 1 0 6.74 4 4 0 0 1-4.77 4.78 4 4 0 0 '
              '1-6.75 0 4 4 0 0 1-4.78-4.77 4 4 0 0 1 0-6.76Z"/>',
              '<path d="m9 12 2 2 4-4"/>'],
    "split": ['<path d="M16 3h5v5"/>', '<path d="M8 3H3v5"/>',
              '<path d="M12 22v-8.3a4 4 0 0 0-1.172-2.872L3 3"/>',
              '<path d="m15 9 6-6"/>'],
    "network": ['<rect x="16" y="16" width="6" height="6" rx="1"/>',
                '<rect x="2" y="16" width="6" height="6" rx="1"/>',
                '<rect x="9" y="2" width="6" height="6" rx="1"/>',
                '<path d="M5 16v-3a1 1 0 0 1 1-1h12a1 1 0 0 1 1 1v3"/>',
                '<path d="M12 12V8"/>'],
}


def _esc(s):
    """Escape the three characters that matter in SVG text."""
    return s.replace("&", "&amp;").replace("<", "&lt;").replace(">", "&gt;")


# ==============================================================================
# Layout
# ==============================================================================
#
# The Cloudflare edge (Access) top middle, Cognito top right, the VPC
# below with the connector feeding one ALB per site. Solid edges carry
# the request: green from the browser through Access and the tunnel to
# site1's ALB, blue to site2's, navy from each ALB to its backend,
# whose self-signed certificate the ALB does not validate. Dashed edges
# are the OIDC sign-in and the connector's outbound traffic. The tunnel
# arrow points down, the way requests travel, though the connector
# opened it from below.
# ==============================================================================

AW, AH = 1640, 880
NH = 96                                    # node height
TITLE_PX, SUB_PX, EDGE_PX = 24, 16, 16

# AWS is an L: Cognito top right, everything else across the bottom. The
# Cloudflare edge sits in its own box top middle, outside AWS.
AWS_OUTLINE = "M1040,30 H1600 V860 H470 V280 H1040 Z"
CF_BOX = (470, 30, 540, 220)               # x, y, w, h

# id: (x, y, width, colour key, icon, title, subtitle)
NODES = {
    "admin":     (40, 70, 300, "purple", "user", "terraform apply",
                  "CLOUDFLARE_API_TOKEN"),
    "browser":   (40, 400, 300, "purple", "globe", "Browser / sftp",
                  "site1|site2|sftp.<zone>"),
    "edge":      (500, 70, 480, "amber", "signpost", "Cloudflare Access",
                  "group allowed · /healthz public"),
    "cognito":   (1080, 70, 480, "blue", "badge", "Cognito user pool",
                  "hosted login · self sign-up → group"),
    "connector": (500, 330, 480, "green", "network", "cloudflared",
                  "one tunnel, three routes · Docker Compose"),
    "nat":       (1250, 330, 330, "navy", "network", "NAT gateway",
                  "the VPC's only way out"),
    "alb1":      (500, 560, 330, "green", "split", "site1 ALB",
                  "internal · site1 ACM cert"),
    "alb2":      (880, 560, 330, "blue", "split", "site2 ALB",
                  "internal · site2 ACM cert"),
    "be1":       (500, 740, 330, "navy", "server", "NGINX site1",
                  "self-signed, 10 years"),
    "be2":       (880, 740, 330, "navy", "server", "NGINX site2",
                  "self-signed, 10 years"),
    "nlb":       (1250, 560, 330, "pink", "split", "SFTP NLB",
                  "internal · layer 4 · TCP 22"),
    "sftpd":     (1250, 740, 330, "pink", "server", "SFTP server",
                  "1 user · key only · chroot"),
}


def _r(nid):
    """Return the bounding box and centre of a node.

    Args:
        nid: Key into NODES.

    Returns:
        (left, top, right, bottom, centre-x, centre-y).
    """
    x, y, w = NODES[nid][0], NODES[nid][1], NODES[nid][2]
    return x, y, x + w, y + NH, x + w / 2, y + NH / 2


# id: (path, colour key, label, label_x, label_y, anchor, dashed)
EDGES = {
    "e_tf":      (f"M{_r('admin')[2]},118 H{_r('edge')[0] - 5}", "purple",
                  "creates it all", 350, 108, "start", False),
    "e_oidc":    (f"M{_r('edge')[2]},118 H{_r('cognito')[0] - 5}", "blue",
                  "OIDC", 1030, 108, "middle", True),
    "e_https":   (f"M190,{_r('browser')[1]} V215 H600 V{_r('edge')[3] + 5}",
                  "green", "HTTPS · Access session", 202, 205, "start",
                  False),
    "e_tunnel":  (f"M740,{_r('edge')[3]} V{_r('connector')[1] - 5}",
                  "green", "one tunnel (dialed out)", 752, 300, "start",
                  False),
    "e_egress":  (f"M{_r('connector')[2]},378 H{_r('nat')[0] - 5}", "navy",
                  "outbound", 1115, 368, "middle", True),
    "e_site1":   (f"M620,{_r('connector')[3]} V{_r('alb1')[1] - 5}",
                  "green", "site1.<zone>", 632, 500, "start", False),
    "e_site2":   (f"M900,{_r('connector')[3]} V{_r('alb2')[1] - 5}",
                  "blue", "site2.<zone>", 912, 515, "start", False),
    "e_back1":   (f"M665,{_r('alb1')[3]} V{_r('be1')[1] - 5}", "navy",
                  "HTTPS", 677, 705, "start", False),
    "e_back2":   (f"M1045,{_r('alb2')[3]} V{_r('be2')[1] - 5}", "navy",
                  "HTTPS", 1057, 705, "start", False),
    "e_sftp":    (f"M960,{_r('connector')[3]} V470 H1415 V{_r('nlb')[1] - 5}",
                  "pink", "sftp.<zone> · ssh://", 1250, 460, "start", False),
    "e_sftpd":   (f"M1415,{_r('nlb')[3]} V{_r('sftpd')[1] - 5}", "pink",
                  "TCP 22", 1427, 705, "start", False),
}


def node_svg(nid, t):
    """Render one service box: rounded panel, icon, title, subtitle.

    Args:
        nid: Key into NODES.
        t: Theme colour map.

    Returns:
        The SVG fragment as a string.
    """
    x, y, w, key, icon, title, sub = NODES[nid]
    colour = t[key]
    scale = 1.25
    isz = 24 * scale
    ix, iy = x + 20, y + (NH - isz) / 2
    tx = x + 20 + isz + 14
    return "".join([
        f'<rect x="{x}" y="{y}" width="{w}" height="{NH}" rx="10" ry="10" '
        f'fill="{t["panel"]}" stroke="{colour}" stroke-width="2"/>',
        f'<g transform="translate({ix},{iy}) scale({scale})" fill="none" '
        f'stroke="{colour}" stroke-width="2" stroke-linecap="round" '
        f'stroke-linejoin="round">' + "".join(ICONS[icon]) + "</g>",
        f'<text x="{tx}" y="{y + NH/2 - 4}" font-family="{FONT}" '
        f'font-size="{TITLE_PX}" font-weight="600" fill="{t["text"]}">'
        f'{_esc(title)}</text>',
        f'<text x="{tx}" y="{y + NH/2 + 22}" font-family="{FONT}" '
        f'font-size="{SUB_PX}" fill="{t["muted"]}">{_esc(sub)}</text>',
    ])


def edge_svg(eid, t):
    """Render one arrow plus its label.

    Args:
        eid: Key into EDGES.
        t: Theme colour map.

    Returns:
        The SVG fragment as a string.
    """
    d, key, label, lx, ly, anchor, dashed = EDGES[eid]
    colour = t[key]
    dash = ' stroke-dasharray="7 6"' if dashed else ""
    out = (f'<path d="{d}" fill="none" stroke="{colour}" stroke-width="2"'
           f'{dash} marker-end="url(#a_{eid})"/>')
    if label:
        out += (f'<text x="{lx}" y="{ly}" text-anchor="{anchor}" '
                f'font-family="{FONT}" font-size="{EDGE_PX}" font-weight="600" '
                f'fill="{colour}">{_esc(label)}</text>')
    return out


def _boundaries(t):
    """Render the dashed AWS and Cloudflare boundaries with captions."""
    x, y, w, h = CF_BOX
    dash = (f'fill="none" stroke="{t["rule"]}" stroke-width="2" '
            f'stroke-dasharray="10 8"')
    cap = f'font-family="{FONT}" font-size="18" font-weight="600"'
    return (f'<path d="{AWS_OUTLINE}" {dash}/>'
            f'<text x="490" y="854" {cap} fill="{t["muted"]}">'
            f'AWS · us-east-1</text>'
            f'<rect x="{x}" y="{y}" width="{w}" height="{h}" rx="14" '
            f'{dash}/>'
            f'<text x="{x + 20}" y="{y + h - 12}" {cap} '
            f'fill="{t["muted"]}">Cloudflare (edge + tunnel endpoint)</text>')


def _legend(t):
    """Render the key for edge colours and dashes, bottom left."""
    x, y = 40, 580
    rows = [("green", False, "site1 request, Access to its ALB"),
            ("blue", False, "site2 request, same tunnel"),
            ("pink", False, "SFTP (SSH over TCP), same tunnel"),
            ("navy", False, "HTTPS to the backend (not validated)"),
            ("muted", True, "sign-in and outbound traffic")]
    out = []
    for i, (key, dashed, text) in enumerate(rows):
        yy = y + i * 32
        dash = ' stroke-dasharray="7 6"' if dashed else ""
        out.append(f'<line x1="{x}" y1="{yy}" x2="{x + 50}" y2="{yy}" '
                   f'stroke="{t[key]}" stroke-width="3"{dash}/>')
        out.append(f'<text x="{x + 64}" y="{yy + 6}" font-family="{FONT}" '
                   f'font-size="{EDGE_PX}" fill="{t["text"]}">'
                   f'{_esc(text)}</text>')
    return "".join(out)


def build_architecture(t):
    """Build the whole diagram for one theme.

    Args:
        t: Theme colour map.

    Returns:
        A complete SVG document as a string.
    """
    out = [f'<svg xmlns="http://www.w3.org/2000/svg" width="{AW}" '
           f'height="{AH}" viewBox="0 0 {AW} {AH}" role="img" '
           f'aria-label="terraform apply creates one Cloudflare Tunnel '
           f'with a route for each of two sites, an Access application '
           f'per site with a Cognito user pool as the OIDC sign-in, and '
           f'the DNS records. A browser connects over HTTPS to Cloudflare '
           f'Access, signs in at the Cognito hosted login, and members of '
           f'the Cognito group allowed get through. Cloudflare sends each '
           f'request down the one tunnel, which the cloudflared connector '
           f'in a private subnet dialed out through the NAT gateway; the '
           f'connector picks the site by host name and checks that site '
           f'internal ALB certificate, and each ALB forwards over HTTPS to '
           f'its own NGINX backend. SFTP clients reach an internal NLB and '
           f'an SFTP server through the same tunnel, using cloudflared '
           f'access ssh on their side. Nothing in the VPC accepts inbound '
           f'connections from the internet.">', "<defs>"]
    # One marker per edge: a shared marker cannot carry per-edge colour.
    for eid, spec in EDGES.items():
        out.append(
            f'<marker id="a_{eid}" viewBox="0 0 10 10" refX="9" refY="5" '
            f'markerWidth="5" markerHeight="5" orient="auto-start-reverse">'
            f'<path d="M0,0 L10,5 L0,10 z" fill="{t[spec[1]]}"/></marker>')
    out.append("</defs>")
    out.append(f'<rect width="{AW}" height="{AH}" fill="{t["bg"]}"/>')

    out.append(_boundaries(t))
    out.append(_legend(t))

    for eid in EDGES:
        out.append(edge_svg(eid, t))
    for nid in NODES:
        out.append(node_svg(nid, t))
    out.append("</svg>")
    return "".join(out)


def main():
    """Write architecture-light.svg and architecture-dark.svg here."""
    for name, theme in THEMES.items():
        path = os.path.join(HERE, f"architecture-{name}.svg")
        with open(path, "w", encoding="utf-8") as fh:
            fh.write(build_architecture(theme))
        print(f"  architecture-{name}.svg")


if __name__ == "__main__":
    main()
