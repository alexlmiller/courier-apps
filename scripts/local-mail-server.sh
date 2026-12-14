#!/bin/bash
# A new, loopback-only Miniflare profile for LiveServerTests. No tenant data or live email bindings.
set -euo pipefail
server=$(cd "${1:-../courier-server}" && pwd)
port=${COURIER_IT_PORT:-8799}
(cd "$server" && node scripts/build-webmail.mjs)
profile=$(mktemp -d "${TMPDIR:-/tmp}/courier-loop.XXXXXXXX")
cd "$profile"
node --input-type=module - "$server" "$port" <<'JS'
import {readFileSync, writeFileSync} from "node:fs";
const [root, port] = process.argv.slice(2);
if (!/^\d{4,5}$/.test(port) || +port > 65535) throw Error("Invalid port");
const {compatibility_date, compatibility_flags, durable_objects, migrations, queues, kv_namespaces, r2_buckets} =
    JSON.parse(readFileSync(root + "/wrangler.jsonc", "utf-8"));
const vars = {OPERATING_MODE: "test", ACCOUNT_ID: "casey", PRIMARY_DOMAIN: "household.test",
    ALLOWED_SENDERS: "casey@household.test", JMAP_TOKEN: "courier-dev-token", FEED_URL_KEY: "local-fixture-feed-key",
    SEND_ENABLED: process.env.COURIER_IT_CALENDAR === "1" ? "false" : "true", SEMANTIC_AI_ENABLED: "false",
    PUBLIC_ORIGIN: "http://127.0.0.1:" + port};
// The calendar suite exercises direct registration and snooze. Advertise the route only
// in this temporary profile. The invalid key fails locally before any APNs request.
if (process.env.COURIER_IT_CALENDAR === "1") {
  Object.assign(vars, {APNS_TEAM_ID: "fixture", APNS_KEY_ID: "fixture", APNS_KEY: "!local-only!"});
}
const config = {name: "courier-loopback", main: root + "/src/index.ts", compatibility_date, compatibility_flags,
    migrations, durable_objects, vars, r2_buckets, kv_namespaces, queues, send_email: [{name:"EMAIL", remote:false}]};
writeFileSync("wrangler.json", JSON.stringify(config));
JS
echo "Temporary profile at $profile"
exec "$server/node_modules/.bin/wrangler" dev --config "$profile/wrangler.json" --local --ip 127.0.0.1 \
    --port "$port" --local-upstream "127.0.0.1:$port" --no-show-interactive-dev-session
