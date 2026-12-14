#!/bin/zsh
# Imports synthetic messages into a local Courier Server (README "Local server").
#   scripts/seed-dev-server.sh [count]
# Refuses any server that is not on localhost.
set -euo pipefail
URL=${COURIER_IT_URL:-http://127.0.0.1:8799/.well-known/jmap}
: "${COURIER_IT_TOKEN:?set COURIER_IT_TOKEN}"
COUNT=${1:-12}
python3 - "$URL" "$COUNT" <<'PY'
import json, os, sys, uuid, random, urllib.request
from email.utils import formatdate
from urllib.parse import urlparse
url, token, count = sys.argv[1], os.environ["COURIER_IT_TOKEN"], int(sys.argv[2])

class NoRedirect(urllib.request.HTTPRedirectHandler):
    def redirect_request(self, *args):
        return None

origin = urlparse(url)
if (origin.scheme not in ("http", "https") or origin.hostname not in ("127.0.0.1", "localhost", "::1")
        or origin.username is not None or origin.password is not None):
    sys.exit("Refusing a non-local Courier URL")

local = urllib.request.build_opener(urllib.request.ProxyHandler({}), NoRedirect())

def req(u, data=None, ctype="application/json"):
    target = urlparse(u)
    if (target.scheme, target.netloc) != (origin.scheme, origin.netloc):
        sys.exit("Refusing a URL outside the local Courier origin")
    r = urllib.request.Request(u, data=data, headers={"Authorization": f"Bearer {token}", "Content-Type": ctype})
    with local.open(r, timeout=30) as response:
        return json.load(response)

s = req(url)
acct = s["primaryAccounts"]["urn:ietf:params:jmap:mail"]
api = lambda calls: req(s["apiUrl"], json.dumps({"using": ["urn:ietf:params:jmap:core", "urn:ietf:params:jmap:mail"], "methodCalls": calls}).encode())["methodResponses"]
inbox = next(m["id"] for m in api([["Mailbox/get", {"accountId": acct, "ids": None}, "0"]])[0][1]["list"] if m["role"] == "inbox")
people = [("Dana Reyes", "dana@example.test"), ("Sam Okafor", "sam@example.test"), ("Priya Nair", "priya@example.test"),
          ("GitHub", "notifications@example.test"), ("Grafana", "alerts@example.test"), ("Lumen Weekly", "news@example.test")]
subjects = ["Lunch on Friday?", "Draft of the Q1 plan", "Re: house closing documents", "[trail-log] PR #24: map legend",
            "[FIRING] disk usage on vm1", "This week in synthetic news", "Photos from the trip", "Can you review the lease?",
            "Invoice 2041", "Quick question about the deck", "Re: dinner plans", "Your order has shipped"]
for i in range(count):
    name, addr = random.choice(people)
    subject = subjects[i % len(subjects)]
    raw = (f"From: {name} <{addr}>\r\nTo: Casey <casey@household.test>\r\nSubject: {subject}\r\n"
           f"Date: {formatdate(localtime=True)}\r\nMessage-ID: <{uuid.uuid4()}@example.test>\r\n"
           f"MIME-Version: 1.0\r\nContent-Type: text/plain; charset=utf-8\r\n\r\n"
           f"Hi Casey,\r\n\r\nThis is synthetic message {i + 1} about {subject.lower()}.\r\n\r\n{name.split()[0]}\r\n")
    blob = req(s["uploadUrl"].replace("{accountId}", acct), raw.encode(), "message/rfc822")["blobId"]
    api([["Email/import", {"accountId": acct, "emails": {"m": {"blobId": blob, "mailboxIds": {inbox: True}}}}, "0"]])
print(f"imported {count} messages")
PY
