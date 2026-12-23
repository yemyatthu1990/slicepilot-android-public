#!/usr/bin/env python3
"""Add or update App Store text (description, keywords, promo, What's New, subtitle) per locale.

Text only. New languages can only be added before a version is submitted: while it is Waiting for Review the API
answers 409 "Cannot create localization after the app version has been submitted for review."
Dry run by default. Copy comes from store_listing/app_store/<locale>.md; credentials from ~/.config/slicepilot/asc.env.

    python3 scripts/upload_appstore_text.py --version 1.22.1 --locales de-DE fr-FR es-ES it ru [--apply]
"""
import argparse, base64, json, os, pathlib, re, sys, time, urllib.error, urllib.request

APP = "6844750901"
COPY = pathlib.Path(__file__).resolve().parent.parent / "store_listing/app_store"
LIMITS = {"description": 4000, "keywords": 100, "promotionalText": 170, "whatsNew": 4000, "subtitle": 30}


def token():
    from cryptography.hazmat.primitives import hashes, serialization
    from cryptography.hazmat.primitives.asymmetric import ec, utils
    env = dict(re.findall(r'export (\w+)="?([^"\n]+)"?', pathlib.Path("~/.config/slicepilot/asc.env").expanduser().read_text()))
    key = serialization.load_pem_private_key(pathlib.Path(os.path.expandvars(os.path.expanduser(env["ASC_KEY_PATH"]))).read_bytes(), None)
    b = lambda x: base64.urlsafe_b64encode(x).rstrip(b"=")
    now = int(time.time())
    head = {"alg": "ES256", "kid": env["ASC_KEY_ID"], "typ": "JWT"}
    msg = b(json.dumps(head).encode()) + b"." + b(json.dumps({"iss": env["ASC_ISSUER_ID"], "iat": now, "exp": now + 900, "aud": "appstoreconnect-v1"}).encode())
    r, s = utils.decode_dss_signature(key.sign(msg, ec.ECDSA(hashes.SHA256())))
    return (msg + b"." + b(r.to_bytes(32, "big") + s.to_bytes(32, "big"))).decode()


def call(method, path, body=None):
    req = urllib.request.Request("https://api.appstoreconnect.apple.com" + path, method=method, data=json.dumps(body).encode() if body else None,
                                 headers={"Authorization": "Bearer " + TOKEN, "Content-Type": "application/json"})
    try:
        with urllib.request.urlopen(req, timeout=60) as r:
            d = r.read()
            return json.loads(d) if d else {}
    except urllib.error.HTTPError as e:
        sys.exit(f"{method} {path} -> {e.code} {e.read().decode()[:1500]}")


def load(loc):
    s = (COPY / f"{loc}.md").read_text(encoding="utf-8")
    sec = {h.split(" (")[0].strip(): t.strip() for h, t in re.findall(r"^## (.+?)\n(.*?)(?=^## |\Z)", s, flags=re.S | re.M)}
    row = lambda name: re.search(r"\| \*\*" + name + r"\*\*[^|]*\| `?([^|`]+?)`? \|", s).group(1).strip()
    ver = {"description": sec["Description"], "keywords": sec["Keywords"], "promotionalText": sec["Promotional Text"], "whatsNew": sec["What's New"],
           "supportUrl": row("Support URL"), "marketingUrl": row("Marketing URL")}
    info = {"name": row("App Name"), "subtitle": row("Subtitle"), "privacyPolicyUrl": row("Privacy Policy URL")}
    for k, v in {**ver, **info}.items():
        if not v or len(v) > LIMITS.get(k, 10**6) or "YE3D" in v:
            sys.exit(f"{loc}: bad {k} ({len(v)} chars)")
    return ver, info


def upsert(kind, parent_kind, parent, loc, attrs, existing):
    if loc in existing:
        call("PATCH", f"/v1/{kind}/{existing[loc]}", {"data": {"type": kind, "id": existing[loc], "attributes": attrs}})
        return "updated"
    call("POST", f"/v1/{kind}", {"data": {"type": kind, "attributes": {"locale": loc, **attrs}, "relationships": {parent_kind: {"data": {"type": parent_kind + "s", "id": parent}}}}})
    return "created"


ap = argparse.ArgumentParser()
ap.add_argument("--version", required=True)
ap.add_argument("--locales", nargs="+", required=True)
ap.add_argument("--apply", action="store_true")
a = ap.parse_args()
copy = {loc: load(loc) for loc in a.locales}
for loc, (v, i) in copy.items():
    print(loc, {k: len(x) for k, x in {**v, **i}.items() if k in LIMITS})
TOKEN = token()
find = lambda: next(v for v in call("GET", f"/v1/apps/{APP}/appStoreVersions?filter[versionString]={a.version}")["data"])
ver = find()
infos = [i for i in call("GET", f"/v1/apps/{APP}/appInfos")["data"] if i["attributes"]["appStoreState"] != "READY_FOR_SALE"]
if len(infos) != 1:
    sys.exit(f"expected one unreleased appInfo, got {len(infos)}")
print("version", a.version, ver["attributes"]["appStoreState"], "| appInfo", infos[0]["attributes"]["appStoreState"])
if not a.apply:
    sys.exit("Dry run OK. Pass --apply to write.")
ids = lambda path: {l["attributes"]["locale"]: l["id"] for l in call("GET", path + "?limit=50")["data"]}
VP, IP = f"/v1/appStoreVersions/{ver['id']}/appStoreVersionLocalizations", f"/v1/appInfos/{infos[0]['id']}/appInfoLocalizations"
for loc, (v, i) in copy.items():
    print(loc, "version text", upsert("appStoreVersionLocalizations", "appStoreVersion", ver["id"], loc, v, ids(VP)))
    print(loc, "name/subtitle", upsert("appInfoLocalizations", "appInfo", infos[0]["id"], loc, i, ids(IP)))
live_v = {l["attributes"]["locale"]: l["attributes"] for l in call("GET", VP + "?limit=50")["data"]}
live_i = {l["attributes"]["locale"]: l["attributes"] for l in call("GET", IP + "?limit=50")["data"]}
for loc, (v, i) in copy.items():
    bad = [k for k in v if (live_v[loc].get(k) or "").strip() != v[k]] + [k for k in i if (live_i[loc].get(k) or "").strip() != i[k]]
    print(loc, "re-read:", "matches" if not bad else f"DIFFERS {bad}")
print("locales now", sorted(live_v), "| state", find()["attributes"]["appStoreState"])
