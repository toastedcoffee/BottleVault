# SPDX-License-Identifier: AGPL-3.0-only
# SPDX-FileCopyrightText: 2025-2026 toastedcoffee
"""qa_client.py - uses the QA site the way a browser does. Called by qa-stack.sh.

  mode      --port N                    how an account is created: open or invite
  register  --port N --accounts FILE    makes one account with two bottles and photos;
                                        an invite code may come on standard input
  photos    --port N --accounts FILE    signs in to every account and loads every photo
  add       --port N --accounts FILE    adds a bottle with a photo to the first account
  login     --port N --accounts FILE --index N    prints the answer's HTTP status
  wrong     --port N                    one failed sign-in, for the security log

It only ever talks to 127.0.0.1. FILE holds the made-up addresses and passwords.
Nothing it prints contains an address, a password or a token.
"""
import argparse
import http.client
import json
import os
import random
import secrets
import struct
import sys
import time
import zlib


class Failed(Exception):
    pass


def request(port, method, path, body=None, token=None, content_type="application/json"):
    """One request; waits and tries again when the site says "too many"."""
    for attempt in range(8):
        connection = http.client.HTTPConnection("127.0.0.1", port, timeout=60)
        headers = {}
        if token:
            headers["Authorization"] = "Bearer " + token
        data = body
        if body is not None:
            headers["Content-Type"] = content_type
            if not isinstance(body, bytes):
                data = json.dumps(body).encode()
        connection.request(method, path, data, headers)
        answer = connection.getresponse()
        content = answer.read()
        connection.close()
        if answer.status != 429:
            return answer.status, answer.getheader("Content-Type") or "", content
        wait = int(answer.getheader("Retry-After") or 10)
        if wait > 90:
            raise Failed("%s: too many attempts, wait %d minutes or start QA again" % (path, wait // 60 + 1))
        time.sleep(wait + 1)
    raise Failed("%s: still too many attempts" % path)


def expect(port, method, path, body=None, token=None, **more):
    status, _, content = request(port, method, path, body, token, **more)
    if status not in (200, 201):
        raise Failed("%s %s answered %d" % (method, path.split("?")[0], status))
    return json.loads(content)


def picture():
    """A small PNG that no other test photo equals."""
    size = 48
    shade = random.randrange(256)
    rows = b"".join(b"\0" + bytes((x * 5 + shade) % 256 if c == 0 else (y * 5) % 256 if c == 1 else shade
                                  for x in range(size) for c in range(3)) for y in range(size))

    def chunk(kind, data):
        return struct.pack(">I", len(data)) + kind + data + struct.pack(">I", zlib.crc32(kind + data))
    return (b"\x89PNG\r\n\x1a\n" + chunk(b"IHDR", struct.pack(">IIBBBBB", size, size, 8, 2, 0, 0, 0))
            + chunk(b"IDAT", zlib.compress(rows)) + chunk(b"IEND", b""))


def upload(port, token, bottle):
    edge = "----qa" + secrets.token_hex(8)
    body = (("--%s\r\nContent-Disposition: form-data; name=\"file\"; filename=\"p.png\"\r\n"
             "Content-Type: image/png\r\n\r\n") % edge).encode() + picture() + ("\r\n--%s--\r\n" % edge).encode()
    expect(port, "POST", "/api/bottles/%s/image" % bottle, body, token,
           content_type="multipart/form-data; boundary=" + edge)


def sign_in(port, account):
    return expect(port, "POST", "/api/auth/login", {"email": account["email"], "password": account["password"]})["accessToken"]


def add_bottle(port, token, product, notes):
    bottle = expect(port, "POST", "/api/bottles", {
        "productId": product, "notes": notes, "rating": 4, "purchaseCost": 41.5, "purchaseDate": "2026-01-02",
        "storageLocation": "shelf 2", "status": "OPENED", "percentageLeft": 70}, token)["id"]
    upload(port, token, bottle)


def read_accounts(path):
    try:
        with open(path, encoding="utf-8") as f:
            return json.load(f)
    except FileNotFoundError:
        return []


def write_accounts(path, accounts):
    with open(path + ".new", "w", encoding="utf-8") as f:
        json.dump(accounts, f, indent=1)
    os.replace(path + ".new", path)


def bottles_of(port, token):
    found = expect(port, "GET", "/api/bottles?size=100", None, token)
    return found["content"] if isinstance(found, dict) else found


def cmd_mode(args):
    status, _, content = request(args.port, "GET", "/api/auth/config")
    # A version from before invites does not know this address.
    print(json.loads(content)["registrationMode"] if status == 200 else "open")


def cmd_register(args):
    code = "" if sys.stdin.isatty() else sys.stdin.read().strip()
    tag = secrets.token_hex(3)
    account = {"email": args.email or "qa-%s@example.com" % tag, "password": secrets.token_urlsafe(18)}
    body = dict(account, displayName="QA " + tag)
    if code:
        body["inviteCode"] = code
    token = expect(args.port, "POST", "/api/auth/register", body)["accessToken"]
    accounts = read_accounts(args.accounts)
    accounts.append(account)
    write_accounts(args.accounts, accounts)
    brand = expect(args.port, "POST", "/api/brands", {"name": "QA Distillery " + tag}, token)["id"]
    product = expect(args.port, "POST", "/api/products", {
        "name": "QA Whiskey " + tag, "brandId": brand, "type": "BOURBON", "size": "700 ml", "abv": 46.3}, token)["id"]
    for i in (1, 2):
        add_bottle(args.port, token, product, "made up, bottle %d \u00e9\u4e2d" % i)
    print("account %d: 1 brand, 1 product, 2 bottles with photos" % len(accounts))


def cmd_photos(args):
    accounts = read_accounts(args.accounts)
    if not accounts:
        raise Failed("there are no made-up accounts")
    bottles = photos = 0
    for n, account in enumerate(accounts, 1):
        token = sign_in(args.port, account)
        for bottle in bottles_of(args.port, token):
            bottles += 1
            if not bottle.get("imagePath"):
                continue
            status, kind, content = request(args.port, "GET", "/api/bottles/%s/image" % bottle["id"], None, token)
            if status != 200 or not (content.startswith(b"\xff\xd8\xff") or content.startswith(b"\x89PNG")):
                raise Failed("a photo of account %d does not load (HTTP %d, %s)" % (n, status, kind))
            photos += 1
    print("accounts=%d bottles=%d photos=%d" % (len(accounts), bottles, photos))


def cmd_add(args):
    account = read_accounts(args.accounts)[0]
    token = sign_in(args.port, account)
    add_bottle(args.port, token, bottles_of(args.port, token)[0]["product"]["id"], "added later")


def cmd_login(args):
    account = read_accounts(args.accounts)[args.index]
    print(request(args.port, "POST", "/api/auth/login", {"email": account["email"], "password": account["password"]})[0])


def cmd_wrong(args):
    print(request(args.port, "POST", "/api/auth/login", {"email": "nobody@example.com", "password": "wrong-password"})[0])


def main():
    p = argparse.ArgumentParser(prog="qa_client.py", allow_abbrev=False)
    p.add_argument("command", choices=("mode", "register", "photos", "add", "login", "wrong"))
    p.add_argument("--port", type=int, required=True)
    p.add_argument("--accounts", default="")
    p.add_argument("--index", type=int, default=0)
    p.add_argument("--email", default="")
    args = p.parse_args()
    try:
        globals()["cmd_" + args.command](args)
    except Failed as e:
        print("qa_client: %s" % e, file=sys.stderr)
        return 1
    except (OSError, http.client.HTTPException, ValueError, KeyError, IndexError) as e:
        print("qa_client: %s: no usable answer from the QA site (%s)" % (args.command, type(e).__name__), file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
